package com.syahifilms.sphere.data

import org.json.JSONArray
import org.json.JSONObject

/** Everything the app does with the backend. Same tables and rules as the website. */
object Repo {

    /** Public editor directory. Fail closed: never query private profiles on an RPC/view error. */
    private suspend fun publicEditors(query: String): org.json.JSONArray =
        Api.select("sp_public_profiles?$query")

    // ---------------- profiles ----------------
    suspend fun loadMe(): Profile? {
        val uid = Api.userId ?: return null
        var row = Api.selectOne("profiles?id=eq.$uid&select=*")
        // email sign-up: profile is created on first login from sign-up details
        val meta = Api.userMeta
        if ((row == null || row.str("role").isBlank()) && meta.str("role").isNotBlank()) {
            try {
                Api.upsert("profiles", JSONObject()
                    .put("id", uid).put("role", meta.str("role"))
                    .put("full_name", meta.str("full_name").ifBlank { Api.email.substringBefore("@") })
                    .put("email", Api.email).put("phone", meta.str("phone")), "id")
            } catch (e: Exception) { }
            row = Api.selectOne("profiles?id=eq.$uid&select=*")
        }
        return row?.let { Profile.from(it) }
    }

    /** Loads the commission % that the admin set (Admin Panel → Settings). */
    suspend fun loadFee() {
        try {
            val v = Api.selectOne("sp_settings?key=eq.platform_fee_percent&select=value")?.str("value")?.toDoubleOrNull()
            if (v != null && v >= 0 && v <= 30) Fees.percent = v
        } catch (e: Exception) { }
    }

    /** Role + number not confirmed yet -> show the "choose role" screen. */
    fun needsOnboarding(p: Profile?): Boolean =
        p == null || p.role.isBlank() || (p.role != "admin" && cleanIndianPhone(p.phone) == null)

    suspend fun saveRoleAndPhone(role: String, name: String, phone: String) {
        val uid = Api.userId ?: throw ApiException(401, "Please log in again")
        Api.upsert("profiles", JSONObject()
            .put("id", uid).put("role", role.uppercase()).put("full_name", name)
            .put("email", Api.email).put("phone", phone), "id")
    }

    suspend fun saveEditorDetails(
        phone: String, categories: List<String>, languages: List<String>, skills: String, experience: Int?,
        price: String, portfolio: String, sample: String
    ) {
        val uid = Api.userId ?: return
        val f = JSONObject()
            .put("phone", phone)
            .put("categories", JSONArray(categories))
            .put("languages", JSONArray(languages))
            .put("skills", JSONArray(skills.split(",").map { it.trim() }.filter { it.isNotBlank() }))
            .put("experience_years", experience ?: JSONObject.NULL)
            .put("price_range", price)
            .put("portfolio_url", portfolio.ifBlank { null } ?: JSONObject.NULL)
            .put("sample_video_url", sample)
        Api.update("profiles?id=eq.$uid", f)
    }

    suspend fun becomeEditor() {
        val uid = Api.userId ?: return
        Api.update("profiles?id=eq.$uid", JSONObject().put("role", "EDITOR"))
    }

    private suspend fun withRatings(list: List<Profile>): List<Profile> {
        if (list.isEmpty()) return list
        val ids = list.joinToString(",") { it.id }
        val rows = Api.select("sp_ratings?editor_id=in.($ids)&select=editor_id,stars")
        val sum = HashMap<String, Double>(); val n = HashMap<String, Int>()
        for (i in 0 until rows.length()) {
            val r = rows.getJSONObject(i); val e = r.str("editor_id")
            sum[e] = (sum[e] ?: 0.0) + r.optDouble("stars", 0.0); n[e] = (n[e] ?: 0) + 1
        }
        list.forEach { p -> val c = n[p.id] ?: 0; p.reviews = c; p.rating = if (c > 0) Math.round((sum[p.id] ?: 0.0) / c * 10) / 10.0 else 0.0 }
        return list
    }

    suspend fun verifiedEditors(category: String? = null): List<Profile> {
        var q = "select=*"
        if (!category.isNullOrBlank()) q += "&categories=cs.${Api.enc("{\"$category\"}")}"
        val me = Api.userId
        return withRatings(publicEditors(q).mapObjects { Profile.from(it) }.filter { it.id != me })
    }

    /** Full profile if you are connected (job / bid / chat), otherwise the public editor details. */
    suspend fun profile(id: String): Profile? {
        val row = Api.selectOne("profiles?id=eq.$id&select=*") ?: publicEditors("id=eq.$id&select=*").let { if (it.length() > 0) it.getJSONObject(0) else null }
        return row?.let { withRatings(listOf(Profile.from(it))).first() }
    }

    suspend fun profilesByIds(ids: Collection<String>): Map<String, Profile> {
        val u = ids.filter { it.isNotBlank() }.distinct()
        if (u.isEmpty()) return emptyMap()
        val full = Api.select("profiles?id=in.(${u.joinToString(",")})&select=*").mapObjects { Profile.from(it) }
        val missing = u.filter { id -> full.none { it.id == id } }
        val pub = if (missing.isEmpty()) emptyList()
            else publicEditors("id=in.(${missing.joinToString(",")})&select=*").mapObjects { Profile.from(it) }
        val list = withRatings(full + pub)
        return list.associateBy { it.id }
    }

    // ---------------- notifications ----------------
    suspend fun notify(userIds: List<String>, title: String, body: String) {
        val ids = userIds.filter { it.isNotBlank() }
        if (ids.isEmpty()) return
        val rows = JSONArray()
        ids.forEach { rows.put(JSONObject().put("user_id", it).put("title", title).put("body", body)) }
        try { Api.insertMany("sp_notifications", rows) } catch (e: Exception) { }
    }

    suspend fun notifications(tab: String = "All", limit: Int = 30): List<Notice> {
        val me = Api.userId ?: return emptyList()
        val audience = if ((com.syahifilms.sphere.ui.AppState.me?.role == "admin")) "" else "&or=(audience.is.null,audience.neq.admin)"
        val tabFilter = when (tab) {
            "Unread" -> "&is_read=eq.false"
            "Projects" -> "&job_id=not.is.null"
            "Admin" -> if ((com.syahifilms.sphere.ui.AppState.me?.role == "admin")) "&audience=eq.admin" else return emptyList()
            else -> ""
        }
        // PostgREST's repeated or query parameters can vary by proxy. Use an explicit AND group.
        val access = if (audience.isEmpty()) "or=(category.is.null,category.neq.messages)" else
            "and=(or(category.is.null,category.neq.messages),or(audience.is.null,audience.neq.admin))"
        return Api.select("sp_notifications?user_id=eq.$me&$access$tabFilter&order=created_at.desc&limit=${limit.coerceIn(30,300)}").mapObjects { Notice.from(it) }
    }

    suspend fun markNoticeRead(id: String) {
        val me = Api.userId ?: return
        require(java.util.UUID.fromString(id).toString() == id)
        Api.update("sp_notifications?id=eq.$id&user_id=eq.$me&is_read=eq.false",
            JSONObject().put("is_read", true).put("read_at", java.time.Instant.now().toString()))
    }

    suspend fun markAllNoticesRead() {
        val me = Api.userId ?: return
        Api.update("sp_notifications?user_id=eq.$me&is_read=eq.false&or=(category.is.null,category.neq.messages)",
            JSONObject().put("is_read", true).put("read_at", java.time.Instant.now().toString()))
    }

    suspend fun clearNotice(n: Notice) {
        val me = Api.userId ?: return
        require(java.util.UUID.fromString(n.id).toString() == n.id)
        require(n.read || !n.important) { "Read important notifications before clearing." }
        Api.delete("sp_notifications?id=eq.${n.id}&user_id=eq.$me&or=(is_read.eq.true,important.eq.false)")
    }

    suspend fun unreadCount(): Int {
        val me = Api.userId ?: return 0
        return Api.select("sp_notifications?user_id=eq.$me&is_read=eq.false&or=(category.is.null,category.neq.messages)&select=id&limit=99").length()
    }

    suspend fun drafts(): List<JobDraft> {
        val me = Api.userId ?: return emptyList()
        return Api.select("sp_job_drafts?client_id=eq.$me&order=updated_at.desc").mapObjects { JobDraft.from(it) }
    }

    suspend fun draft(id: String): JobDraft? {
        val me = Api.userId ?: return null
        require(java.util.UUID.fromString(id).toString() == id)
        return Api.selectOne("sp_job_drafts?id=eq.$id&client_id=eq.$me")?.let { JobDraft.from(it) }
    }

    suspend fun saveDraft(id: String, data: JSONObject) {
        val me = Api.userId ?: throw ApiException(401, "Please log in again")
        require(java.util.UUID.fromString(id).toString() == id)
        val row = JSONObject().put("id", id).put("client_id", me).put("data", data)
            .put("updated_at", java.time.Instant.now().toString())
        Api.upsert("sp_job_drafts", row, "id")
        if (draft(id) == null) throw ApiException(403, "Draft could not be saved")
    }

    suspend fun deleteDraft(id: String) {
        val me = Api.userId ?: return
        require(java.util.UUID.fromString(id).toString() == id)
        Api.delete("sp_job_drafts?id=eq.$id&client_id=eq.$me")
    }

    // ---------------- jobs ----------------
    suspend fun job(id: String): Job? = Api.selectOne("sp_jobs?id=eq.$id&select=*")?.let { Job.from(it) }

    /** All open work (every category), newest first. The app lets the editor filter it. */
    suspend fun openJobs(): List<Job> {
        val me = Api.userId ?: return emptyList()
        val q = "sp_jobs?status=eq.open&client_id=neq.$me" +
            "&or=(deadline.is.null,deadline.gte.${todayIST()})&order=created_at.desc&select=*"
        return Api.select(q).mapObjects { Job.from(it) }
    }

    suspend fun myClientJobs(): List<Job> {
        val me = Api.userId ?: return emptyList()
        return Api.select("sp_jobs?client_id=eq.$me&order=created_at.desc&select=*").mapObjects { Job.from(it) }
    }

    suspend fun myEditorJobs(): List<Job> {
        val me = Api.userId ?: return emptyList()
        return Api.select("sp_jobs?assigned_editor=eq.$me&order=created_at.desc&select=*").mapObjects { Job.from(it) }
    }

    suspend fun postJob(
        me: Profile, category: String, description: String, budget: Double,
        deadline: String?, filesLink: String, presetEditor: String?, language: String = "",
        title: String = "", videoLength: String = "", videoFormat: String = "",
        styleNotes: String = "", referenceLinks: String = "",
        attachments: List<ProjectAttachment> = emptyList(), requestId: String = java.util.UUID.randomUUID().toString(), aiAssisted: Boolean = false
    ): String {
        require(Api.userId == me.id) { "Please log in again" }
        require(attachments.size <= 5 && attachments.all { it.path.startsWith(me.id + "/raw/") && it.size in 1L..(50L * 1024 * 1024) && (if (it.reference) it.type.startsWith("video/") else it.type.startsWith("image/") || it.type.startsWith("video/")) })
        require(java.util.UUID.fromString(requestId).toString() == requestId)
        if (Api.selectOne("sp_jobs?id=eq.$requestId&client_id=eq.${me.id}&select=id") != null) return requestId
        require(validProjectReferenceLinks(referenceLinks)) { "Use supported HTTPS reference links only." }
        val normalizedLanguages = language.split(",").map { it.trim() }.filter { it in Config.LANGUAGES }.distinct().take(4).joinToString(", ")
        val row = JSONObject()
            .put("id", requestId).put("client_id", me.id).put("category", category).put("description", description)
            .put("raw_files", JSONArray(attachments.map { it.json() }))
            .put("budget", budget).put("deadline", deadline ?: JSONObject.NULL)
            .put("files_link", filesLink.ifBlank { null } ?: JSONObject.NULL)
            .put("language", normalizedLanguages.ifBlank { null } ?: JSONObject.NULL)
            .put("title", title.ifBlank { null } ?: JSONObject.NULL)
            .put("video_length", videoLength.ifBlank { null } ?: JSONObject.NULL)
            .put("video_format", videoFormat.ifBlank { null } ?: JSONObject.NULL)
            .put("style_notes", styleNotes.ifBlank { null } ?: JSONObject.NULL)
            .put("reference_links", referenceLinks.ifBlank { null } ?: JSONObject.NULL)
            .put("revisions_expected", JSONObject.NULL)
            .put("ai_assisted", aiAssisted)
            .put("status", if (presetEditor != null) "negotiating" else "open")
            .put("assigned_editor", presetEditor ?: JSONObject.NULL)
        val created = try { Api.insert("sp_jobs", row) } catch (e: Exception) {
            val existing = try { Api.selectOne("sp_jobs?id=eq.$requestId&client_id=eq.${me.id}&select=id") } catch (_: Exception) { null }
            if (existing == null) throw e
            existing
        }
        if (created == null || created.str("id") != requestId) {
            if (Api.selectOne("sp_jobs?id=eq.$requestId&client_id=eq.${me.id}&select=id") == null)
                throw ApiException(503, "Project status uncertain. Check My Projects before retrying.")
        }
        try {
        if (presetEditor != null) {
            notify(listOf(presetEditor), "You were hired directly!", "${me.name} hired you for a $category project. Propose your price.")
        } else {
            val eds = publicEditors("categories=cs.${Api.enc("{\"$category\"}")}&select=id")
            notify(eds.mapObjects { it.str("id") }, "New Job Posted", "$category job posted — Budget ${money(budget)}")
        }
        } catch (_: Exception) { }
        return requestId
    }

    suspend fun placeBid(me: Profile, job: Job, amount: Double, message: String) {
        try {
            Api.insert("sp_applications", JSONObject()
                .put("job_id", job.id).put("editor_id", me.id)
                .put("message", message.ifBlank { "I would love to work on this project." })
                .put("bid_amount", amount))
        } catch (e: ApiException) {
            if (e.pgCode == "23505") throw ApiException(409, "You have already placed a bid on this job.")
            if (e.pgCode == "42501" || e.message?.contains("row-level security") == true) {
                throw ApiException(403, if (!me.verified && me.role != "admin") Config.VERIFY_MSG else "This job is no longer open.")
            }
            throw e
        }
        notify(listOf(job.clientId), "New Bid Received", "${me.name} bid ${money(amount)} on your ${job.category} job.")
    }

    /** Paid works done by this editor (client has paid: in-progress or later). */
    suspend fun paidWorks(): Int {
        val me = Api.userId ?: return 0
        return Api.select("sp_jobs?assigned_editor=eq.$me&status=in.(in-progress,delivered,approved,closed)&select=id&limit=50").length()
    }

    /** How many bids this user has placed in total. */
    suspend fun myBidCount(): Int {
        val me = Api.userId ?: return 0
        return Api.select("sp_applications?editor_id=eq.$me&select=id&limit=50").length()
    }

    suspend fun bids(jobId: String): List<Bid> =
        Api.select("sp_applications?job_id=eq.$jobId&order=created_at.asc&select=*").mapObjects { Bid.from(it) }

    suspend fun selectEditor(job: Job, editorId: String, bidAmount: Double?) {
        val f = JSONObject().put("assigned_editor", editorId).put("status", "negotiating")
        if (bidAmount != null && bidAmount > 0) f.put("proposed_amount", bidAmount).put("proposed_by", editorId)
        Api.update("sp_jobs?id=eq.${job.id}", f)
        try { Api.update("sp_applications?job_id=eq.${job.id}&editor_id=eq.$editorId", JSONObject().put("status", "selected")) } catch (e: Exception) { }
        notify(listOf(editorId), "You got selected!", "The client selected you for the project. Please confirm the final price.")
    }

    suspend fun proposeAmount(me: Profile, job: Job, amount: Double, iAmClient: Boolean) {
        Api.update("sp_jobs?id=eq.${job.id}", JSONObject().put("proposed_amount", amount).put("proposed_by", me.id))
        val other = if (iAmClient) job.assignedEditor else job.clientId
        notify(listOf(other), "New Amount Proposed", "${money(amount)} proposed for your ${job.category} project.")
    }

    suspend fun acceptAmount(job: Job) {
        val amt = job.proposedAmount ?: return
        Api.update("sp_jobs?id=eq.${job.id}", JSONObject()
            .put("locked_amount", amt).put("budget", amt).put("status", "payment-pending"))
        notify(listOf(job.clientId), "Amount Locked 🔒", "Final amount ${money(amt)} is locked. Please make the payment.")
        notify(listOf(job.assignedEditor), "Amount Locked 🔒", "Final amount ${money(amt)} is locked. Waiting for the client's payment.")
    }

    /**
     * Website and Android must use the same protected project workflow.
     * Directly writing sp_jobs.status='delivered' is rejected by sp_jobs_api_guard.
     */
    data class PreviewStage(
        val sent: Boolean,
        val approved: Boolean,
        val previewId: String,
        val previewUrl: String
    )

    suspend fun previewStage(jobId: String): PreviewStage {
        val work = Api.selectOne("sp_project_work?job_id=eq.$jobId&select=preview_at,preview_approved_at,preview_link")
        val file = Api.selectOne("sp_project_files?job_id=eq.$jobId&kind=eq.preview&status=eq.ready&select=id,external_url&order=version.desc&limit=1")
        val sentAt = work?.str("preview_at") ?: ""
        val acceptedAt = work?.str("preview_approved_at") ?: ""
        val approved = try {
            sentAt.isNotBlank() && acceptedAt.isNotBlank() &&
                !java.time.OffsetDateTime.parse(acceptedAt).toInstant()
                    .isBefore(java.time.OffsetDateTime.parse(sentAt).toInstant())
        } catch (_: Exception) { false }
        return PreviewStage(
            sent = sentAt.isNotBlank(),
            approved = approved,
            previewId = file?.str("id") ?: "",
            previewUrl = file?.str("external_url").orEmpty().ifBlank { work?.str("preview_link") ?: "" }
        )
    }

    suspend fun submitPreview(job: Job, link: String) {
        if (!link.startsWith("https://", ignoreCase = true))
            throw ApiException(400, "Please use an HTTPS preview link")
        // This RPC creates the preview record, updates the project clock and notifies the client.
        Api.rpc("sp_files_add_link", JSONObject()
            .put("p_job", job.id).put("p_kind", "preview").put("p_url", link)
            .put("p_name", "Watermarked preview").put("p_note", JSONObject.NULL))
    }

    suspend fun approvePreview(job: Job) {
        // Server validates current client, current job and submitted preview.
        Api.rpc("sp_approve_preview", JSONObject().put("p_job", job.id))
    }

    suspend fun submitFinal(job: Job, approvedPreviewId: String, link: String) {
        if (approvedPreviewId.isBlank())
            throw ApiException(400, "Send a watermarked preview before the final file")
        if (!link.startsWith("https://", ignoreCase = true))
            throw ApiException(400, "Please use an HTTPS final video link")
        Api.rpc("sp_final_submit", JSONObject()
            .put("p_job", job.id).put("p_preview", approvedPreviewId)
            .put("p_final_link", link).put("p_note", JSONObject.NULL))
    }

    /** Payment release is server-only; never update payment fields from Android. */
    suspend fun approve(job: Job): String {
        val result = Api.function("release-payout", JSONObject().put("jobId", job.id))
        if (!result.optBoolean("ok", false))
            throw ApiException(409, result.str("error").ifBlank { "Payment release was not confirmed. Check the project's payment status." })
        return result.str("payout")
    }

    suspend fun extendDeadline(job: Job, date: String) {
        Api.update("sp_jobs?id=eq.${job.id}", JSONObject().put("deadline", date))
    }

    suspend fun rate(job: Job, score: Int, review: String) {
        if (score !in -3..3) throw ApiException(400, "Choose a rating from −3 to +3.")
        // This RPC records both modern rating and legacy stars atomically.
        Api.rpc("sp_rating_submit", JSONObject()
            .put("p_job", job.id).put("p_score", score)
            .put("p_feedback", review.ifBlank { null } ?: JSONObject.NULL))
    }

    suspend fun hasRated(jobId: String): Boolean =
        Api.select("sp_project_ratings?job_id=eq.$jobId&select=id&limit=1").length() > 0

    // ---------------- chat ----------------
    data class Conversation(val otherId: String, val last: ChatMessage)

    suspend fun conversations(): List<Conversation> {
        val me = Api.userId ?: return emptyList()
        val msgs = Api.select("sp_messages?or=(sender_id.eq.$me,receiver_id.eq.$me)&order=created_at.desc&limit=300&select=*")
            .mapObjects { ChatMessage.from(it) }
        val clears = HashMap<String, String>()
        try {
            val rows = Api.select("sp_chat_clears?user_id=eq.$me&select=other_id,cleared_at")
            for (i in 0 until rows.length()) { val r = rows.getJSONObject(i); clears[r.str("other_id")] = r.str("cleared_at") }
        } catch (e: Exception) { }
        val seen = LinkedHashMap<String, ChatMessage>()
        msgs.forEach { m ->
            val other = if (m.senderId == me) m.receiverId else m.senderId
            val c = clears[other]
            val hidden = c != null && c.isNotBlank() && try {
                java.time.OffsetDateTime.parse(m.createdAt).toInstant() <= java.time.OffsetDateTime.parse(c).toInstant()
            } catch (e: Exception) { false }
            if (!hidden && !seen.containsKey(other)) seen[other] = m
        }
        return seen.map { Conversation(it.key, it.value) }
    }

    suspend fun thread(otherId: String): List<ChatMessage> {
        val me = Api.userId ?: return emptyList()
        val cleared = clearedAt(otherId)
        val q = "sp_messages?or=(and(sender_id.eq.$me,receiver_id.eq.$otherId),and(sender_id.eq.$otherId,receiver_id.eq.$me))" +
            (if (cleared.isNotBlank()) "&created_at=gt.${Api.enc(cleared)}" else "") +
            "&order=created_at.desc,id.desc&limit=500&select=*"
        return Api.select(q).mapObjects { ChatMessage.from(it) }.asReversed()
    }

    // ---------------- block / clear chat ----------------
    suspend fun iBlocked(otherId: String): Boolean {
        val me = Api.userId ?: return false
        return Api.select("sp_blocks?blocker_id=eq.$me&blocked_id=eq.$otherId&select=blocked_id").length() > 0
    }
    suspend fun setBlocked(otherId: String, block: Boolean) {
        val me = Api.userId ?: return
        if (block) {
            try { Api.insert("sp_blocks", JSONObject().put("blocker_id", me).put("blocked_id", otherId)) }
            catch (e: ApiException) { if (e.pgCode != "23505") throw e }
        } else Api.delete("sp_blocks?blocker_id=eq.$me&blocked_id=eq.$otherId")
    }
    suspend fun clearedAt(otherId: String): String {
        val me = Api.userId ?: return ""
        return Api.selectOne("sp_chat_clears?user_id=eq.$me&other_id=eq.$otherId&select=cleared_at")?.str("cleared_at") ?: ""
    }
    suspend fun clearChat(otherId: String) {
        val me = Api.userId ?: return
        Api.upsert("sp_chat_clears", JSONObject().put("user_id", me).put("other_id", otherId)
            .put("cleared_at", java.time.Instant.now().toString()), "user_id,other_id")
    }

    suspend fun markDelivered() {
        val me = Api.userId ?: return
        try { Api.update("sp_messages?receiver_id=eq.$me&delivered_at=is.null", JSONObject().put("delivered_at", java.time.Instant.now().toString())) } catch (e: Exception) { }
    }

    suspend fun markRead(otherId: String) {
        val me = Api.userId ?: return
        try { Api.update("sp_messages?receiver_id=eq.$me&sender_id=eq.$otherId&read_at=is.null", JSONObject().put("read_at", java.time.Instant.now().toString())) } catch (e: Exception) { }
    }

    suspend fun unreadByUser(): Map<String, Int> {
        val me = Api.userId ?: return emptyMap()
        val rows = Api.select("sp_messages?receiver_id=eq.$me&read_at=is.null&select=sender_id&limit=500")
        val out = HashMap<String, Int>()
        for (i in 0 until rows.length()) { val s = rows.getJSONObject(i).str("sender_id"); out[s] = (out[s] ?: 0) + 1 }
        return out
    }

    /** Photo / video in chat: upload, then send as a message. */
    suspend fun sendMedia(me: Profile, otherId: String, bytes: ByteArray, mime: String, caption: String) {
        val kind = when { mime.startsWith("image/") -> "image"; mime.startsWith("video/") -> "video"; else -> throw ApiException(400, "You can send photos and videos here.") }
        if (bytes.size > 50 * 1024 * 1024) throw ApiException(400, "File is bigger than 50 MB. Share big videos as a Google Drive link.")
        val ext = mime.substringAfter("/").substringBefore(";").filter { it.isLetterOrDigit() }.take(5).ifBlank { if (kind == "image") "jpg" else "mp4" }
        val path = "${me.id}/chat/${System.currentTimeMillis()}.$ext"
        Api.uploadBytes("sphere-chat", path, bytes, mime)
        Api.insert("sp_messages", JSONObject().put("sender_id", me.id).put("receiver_id", otherId)
            .put("text", caption).put("media_path", path).put("media_type", kind))
        notify(listOf(otherId), "New Message", "${me.name}: ${if (kind == "image") "📷 Photo" else "🎥 Video"}")
    }

    suspend fun updateName(name: String) {
        val me = Api.userId ?: return
        Api.update("profiles?id=eq.$me", JSONObject().put("full_name", name))
    }

    suspend fun sendMessage(me: Profile, otherId: String, text: String, messageId: String = java.util.UUID.randomUUID().toString()) {
        require(Api.userId == me.id) { "Session changed. Please log in again." }
        require(java.util.UUID.fromString(messageId).toString() == messageId)
        val saved = try {
            Api.insert("sp_messages", JSONObject().put("id", messageId).put("sender_id", me.id).put("receiver_id", otherId).put("text", text))
                ?: throw ApiException(503, "Message confirmation unavailable")
        } catch (e: ApiException) {
            if (e.pgCode == "23505") {
                // A timed-out request may have succeeded. Only accept the same sender/receiver/id.
                val prior = Api.selectOne("sp_messages?id=eq.$messageId&sender_id=eq.${me.id}&receiver_id=eq.$otherId&select=id")
                if (prior != null) return
            }
            if (e.pgCode == "42501" || e.message?.contains("row-level security") == true)
                throw ApiException(403, "Message not sent. You cannot message this person right now.")
            throw e
        }
        // Never put unmoderated text in notifications. The same backend moderation as web is authoritative.
        if (saved.str("mod_status") == "held") {
            try { Api.function("sphere-moderate", JSONObject().put("messageId", messageId)) }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) { }
        } else if (saved.str("mod_status") != "blocked") {
            notify(listOf(otherId), "New Message", "You have a new message on Sphere.")
        }
    }

    suspend fun lastSeen(otherId: String): String {
        val result = JSONObject(Api.rpc("sp_last_seen", JSONObject().put("p_other", otherId)))
        return if (result.optBoolean("visible", false)) result.str("last_seen_at") else ""
    }

    // ---------------- saved editors ----------------
    suspend fun isSaved(editorId: String): Boolean {
        val me = Api.userId ?: return false
        return Api.select("sp_saved?user_id=eq.$me&editor_id=eq.$editorId&select=editor_id").length() > 0
    }

    suspend fun setSaved(editorId: String, saved: Boolean) {
        val me = Api.userId ?: return
        if (saved) {
            try { Api.insert("sp_saved", JSONObject().put("user_id", me).put("editor_id", editorId)) }
            catch (e: ApiException) { if (e.pgCode != "23505") throw e }
        } else Api.delete("sp_saved?user_id=eq.$me&editor_id=eq.$editorId")
    }

    // ---------------- reports ----------------
    suspend fun report(jobId: String?, reason: String, details: String) {
        val me = Api.userId ?: return
        Api.insert("sp_reports", JSONObject().put("job_id", jobId ?: JSONObject.NULL)
            .put("reporter_id", me).put("reason", reason).put("details", details))
    }
}

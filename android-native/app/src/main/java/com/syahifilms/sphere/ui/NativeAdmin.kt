package com.syahifilms.sphere.ui

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.foundation.text.KeyboardOptions
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.navigation.NavHostController
import com.syahifilms.sphere.data.*
import org.json.JSONObject
import org.json.JSONArray

private fun adminProfilesState(p: JSONObject?, videos: Set<String>): String {
    if (p == null) return "Unknown"
    val bio = p.str("bio").isNotBlank()
    val skills = p.optJSONArray("skills")?.strings()?.any { it.isNotBlank() } ?: p.str("skills").takeUnless { it == "[]" }.orEmpty().isNotBlank()
    val portfolio = p.str("portfolio_url").isNotBlank() || p.str("sample_video_url").isNotBlank() || p.str("id") in videos
    return if (bio && skills && portfolio) "Complete" else if (bio || skills || portfolio) "Partial" else "Incomplete"
}

/** Native dashboard; privileged verification actions use existing PIN-protected server RPCs. */
private data class VerificationAction(val id:String,val name:String,val action:String)
@Composable
fun NativeAdminScreen(nav: NavHostController) {
    val me = AppState.me
    if (me?.role != "admin") {
        Page("Access denied", onBack = { nav.popBackStack() }) { MutedText("This page is for admins only.") }
        return
    }
    var tab by remember(me.id) { mutableStateOf("Overview") }
    var role by remember { mutableStateOf("Everyone") }
    var query by remember { mutableStateOf("") }
    var search by remember { mutableStateOf("") }
    var completeness by remember { mutableStateOf("All") }
    var verification by remember { mutableStateOf("All") }
    var queue by remember { mutableStateOf("New") }
    val ctx=LocalContext.current
    val scope=rememberCoroutineScope()
    var selected by remember(me.id) { mutableStateOf<VerificationAction?>(null) }
    var actionBusy by remember(me.id) { mutableStateOf(false) }
    var refresh by remember(me.id) { mutableIntStateOf(0) }
    Page("Admin Panel", onBack = { nav.popBackStack() }) {
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf("Overview", "Users", "Verification").forEach { t -> FilterChip(selected = tab == t, onClick = { tab = t }, label = { Text(t) }) }
        }
        MutedText("Verification actions require your authorized admin PIN. Other privileged workflows remain on web.", 12)
        if (tab == "Overview" || tab == "Users") {
            val stats = load(me.id) { JSONObject(Api.rpc("sp_admin_overview", JSONObject())) }
            when {
                stats.error != null -> ErrorBox(stats.error) { stats.reload() }
                stats.data == null -> Loading()
                else -> {
                    val ov = stats.data!!
                    CardBox {
                        listOf("users" to "Total users", "clients" to "Clients", "editors" to "Editors", "verified_editors" to "Verified editors",
                            "active_projects" to "Active projects", "completed" to "Completed projects", "pending_payments" to "Waiting for payment",
                            "pending_refunds" to "Refunds in progress").forEach { (key, label) -> KeyValue(label, ov.str(key).ifBlank { "Unavailable" }) }
                    }
                }
            }
        }
        if (tab == "Users") {
            Dropdown("Role", role, listOf("Everyone", "Clients", "Editors", "Admins")) { role = it; completeness = "All"; verification = "All" }
            Field(query, { query = it.take(100) }, "Search users", "Name, email or phone")
            PrimaryButton("Search") { search = query.trim() }
            val rows = load(me.id, role, search) {
                val roleKey = when(role) { "Clients" -> "CLIENT"; "Editors" -> "EDITOR"; "Admins" -> "ADMIN"; else -> "all" }
                val list = JSONArray(Api.rpc("sp_admin_users", JSONObject().put("p_search", search.ifBlank { null } ?: JSONObject.NULL).put("p_role", roleKey).put("p_limit", 200))).mapObjects { it }
                if (role != "Editors") Triple(list, emptyMap<String,JSONObject>(), emptySet<String>())
                else {
                    val profiles = JSONArray(Api.rpc("sp_admin_profiles", JSONObject().put("p_role", "EDITOR").put("p_verified", JSONObject.NULL))).mapObjects { it }.associateBy { it.str("id") }
                    val videos = Api.select("sp_portfolio?select=editor_id,video_url&video_url=not.is.null&limit=2000").mapObjects { it }.filter { it.str("video_url").isNotBlank() }.map { it.str("editor_id") }.toSet()
                    Triple(list, profiles, videos)
                }
            }
            if (role == "Editors") {
                Dropdown("Profile completeness", completeness, listOf("All", "Complete", "Partial", "Incomplete")) { completeness = it }
                Dropdown("Verification", verification, listOf("All", "Verified", "Unverified")) { verification = it }
            }
            val data = rows.data
            when {
                rows.error != null -> ErrorBox(rows.error) { rows.reload() }
                data == null -> Loading()
                else -> {
                    val filtered = data.first.filter { u ->
                        val profile = data.second[u.str("id")]
                        val state = adminProfilesState(profile, data.third)
                        val verified = profile?.optBoolean("is_verified", false) ?: u.optBoolean("verified", false)
                        (role != "Editors" || completeness == "All" || state == completeness) &&
                            (role != "Editors" || verification == "All" || verified == (verification == "Verified"))
                    }
                    MutedText("Showing ${filtered.size} of ${data.first.size} loaded users (limit 200)")
                    if (filtered.isEmpty()) MutedText("No matching users")
                    filtered.forEach { u -> CardBox {
                        Text(u.str("name").ifBlank { "User" }, fontWeight = FontWeight.Bold)
                        MutedText(u.str("role") + if (u.optBoolean("verified", false)) " · Verified" else "")
                        if (role == "Editors") KeyValue("Profile", adminProfilesState(data.second[u.str("id")], data.third))
                        KeyValue("Projects", u.str("projects").ifBlank { "—" })
                    } }
                }
            }
        }
        if (tab == "Verification") {
            val queues = load(me.id,refresh) {
                val list = JSONArray(Api.rpc("sp_admin_verifications", JSONObject())).mapObjects { it }
                val outreach = JSONArray(Api.rpc("sp_admin_editor_outreach_list", JSONObject())).mapObjects { it.str("id") }.toSet()
                val verified = JSONArray(Api.rpc("sp_admin_profiles", JSONObject().put("p_role", "EDITOR").put("p_verified", true))).mapObjects { it }
                Triple(list, outreach, verified)
            }
            val data = queues.data
            when {
                queues.error != null -> ErrorBox(queues.error) { queues.reload() }
                data == null -> Loading()
                else -> {
                    val items = data.first
                    val tabs = linkedMapOf(
                        "New" to items.filter { it.str("status") != "rejected" && it.str("id") !in data.second },
                        "Messaged" to items.filter { it.str("status") != "rejected" && it.str("id") in data.second },
                        "Paid" to items.filter { it.str("status") != "rejected" && it.str("fee_status") == "confirmed" },
                        "Promo video" to items.filter { it.str("status") != "rejected" && it.str("id") !in data.second && it.str("proof_video").isNotBlank() },
                        "Rejected" to items.filter { it.str("status") == "rejected" },
                        "Verified" to data.third)
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        tabs.forEach { (key, value) -> FilterChip(selected = queue == key, onClick = { queue = key }, label = { Text("$key (${value.size})") }) }
                    }
                    MutedText("Confirmed fee does not mean verification is approved.", 12)
                    val shown = tabs[queue].orEmpty()
                    if (shown.isEmpty()) MutedText("No editors in this queue")
                    shown.forEachIndexed { index,u -> CardBox {
                        val name=u.str("name").ifBlank { u.str("full_name").ifBlank { "Editor" } }
                        val id=u.str("id")
                        Text("${index+1}. $name", fontWeight = FontWeight.Bold)
                        if (queue != "Verified") { KeyValue("Status", u.str("status")); KeyValue("Fee", u.str("fee_status")) }
                        else MutedText("Verified editor")
                        if(id.isNotBlank() && queue!="Verified") {
                            if(queue=="Rejected") TextButton(enabled=!actionBusy,onClick={selected=VerificationAction(id,name,"reopen")}){Text("Move to New")}
                            else {
                                Row {
                                    TextButton(enabled=!actionBusy,onClick={selected=VerificationAction(id,name,if(id in data.second) "unmark" else "mark")}){Text(if(id in data.second) "Move to New" else "Mark messaged")}
                                    TextButton(enabled=!actionBusy,onClick={selected=VerificationAction(id,name,"reject")}){Text("Reject")}
                                }
                                TextButton(enabled=!actionBusy,onClick={selected=VerificationAction(id,name,"verify")}){Text("Approve verification")}
                            }
                        }
                    } }
                }
            }
        }
    }
    selected?.let { item ->
        var pin by remember(item) { mutableStateOf("") }
        var note by remember(item) { mutableStateOf("") }
        val label=when(item.action){"verify"->"Approve verification";"reject"->"Reject application";"reopen"->"Reopen application";"mark"->"Mark messaged";else->"Move to New"}
        AlertDialog(onDismissRequest={if(!actionBusy)selected=null},title={Text(label)},text={
            Column {
                Text("Editor: ${item.name}")
                MutedText("This changes the real verification queue. Only authorized administrators should confirm.",12)
                if(item.action=="reject") Field(note,{note=it.take(500)},"Reason shown to editor",minLines=2)
                OutlinedTextField(pin,{pin=it.take(32)},label={Text("Admin PIN")},singleLine=true,visualTransformation=PasswordVisualTransformation(),keyboardOptions=KeyboardOptions(keyboardType=KeyboardType.Password))
            }
        },confirmButton={
            TextButton(enabled=!actionBusy && pin.isNotBlank() && (item.action!="reject"||note.isNotBlank()),onClick={
                val entered=pin;pin="";actionBusy=true
                scope.launch {
                    try {
                        require(Api.userId==me.id && AppState.me?.role=="admin")
                        when(item.action){
                            "verify"->Api.rpc("sp_verify_editor",JSONObject().put("p_editor",item.id).put("p_category","").put("p_pin",entered))
                            "mark","unmark"->Api.rpc("sp_admin_editor_outreach_set",JSONObject().put("p_editor",item.id).put("p_mark",item.action=="mark").put("p_pin",entered))
                            else->{
                                Api.rpc("sp_ed_review",JSONObject().put("p_editor",item.id).put("p_action",item.action).put("p_note",note.ifBlank{null}?:JSONObject.NULL).put("p_pin",entered))
                                if(item.action=="reopen") Api.rpc("sp_admin_editor_outreach_set",JSONObject().put("p_editor",item.id).put("p_mark",false).put("p_pin",entered))
                            }
                        }
                        toast(ctx,"Server confirmed update")
                    }catch(e:CancellationException){throw e}
                    catch(_:Exception){toast(ctx,"Update not confirmed. Refresh the queue before retrying. Check admin PIN and permissions.")}
                    finally{actionBusy=false;selected=null;refresh++}
                }
            }){Text(if(actionBusy)"Working…" else "Confirm")}
        },dismissButton={TextButton(enabled=!actionBusy,onClick={selected=null}){Text("Cancel")}})
    }

}

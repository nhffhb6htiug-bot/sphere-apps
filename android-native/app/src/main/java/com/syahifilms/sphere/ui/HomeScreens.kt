@file:OptIn(ExperimentalMaterial3Api::class)

package com.syahifilms.sphere.ui

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.ui.layout.ContentScale
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.FavoriteBorder
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.navigation.NavHostController
import com.syahifilms.sphere.R
import com.syahifilms.sphere.data.*
import kotlinx.coroutines.launch

@Composable
fun BellAction(nav: NavHostController) {
    val unread = load(Unit) { Repo.unreadCount() }
    IconButton(onClick = { nav.go("notifications") }) {
        BadgedBox(badge = { if ((unread.data ?: 0) > 0) Badge { Text("${unread.data}") } }) {
            Icon(Icons.Filled.Notifications, "Notifications")
        }
    }
}

@Composable
fun HomeScreen(nav: NavHostController) {
    val me = AppState.me
    if (me == null) {
        LaunchedEffect(Unit) { nav.resetTo("splash") }
        return
    }
    Page("Sphere", bottomBar = { MainBottomBar(nav, "home") }, hideTopBar = true) {
        WebsiteHomeHeader(nav, AppState.editorSide)
        if (AppState.editorSide) EditorHome(nav, me) else ClientHome(nav, me)
    }
}

@Composable
private fun WebsiteSearchBar(nav: NavHostController, editor: Boolean = false) {
    var term by remember { mutableStateOf("") }
    val submit = {
        nav.go("search/" + Uri.encode(term.ifBlank { if (editor) "jobs" else "editors" }))
    }
    TextField(
        value = term,
        onValueChange = { term = it },
        placeholder = {
            Text(
                if(editor) "Search jobs, skills, projects…" else "Search editors, jobs, projects…",
                maxLines = 1, fontSize = 13.sp
            )
        },
        leadingIcon = { Icon(Icons.Outlined.Search, "Search") },
        trailingIcon = {
            IconButton(onClick = submit) { Icon(Icons.AutoMirrored.Filled.ArrowForward, "Find") }
        },
        singleLine = true,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        keyboardActions = KeyboardActions(onSearch = { submit() }),
        modifier = Modifier.fillMaxWidth().padding(vertical = 12.dp)
            .clip(RoundedCornerShape(28.dp)),
        shape = RoundedCornerShape(28.dp),
        colors = TextFieldDefaults.colors(
            focusedContainerColor = SphereSurface,
            unfocusedContainerColor = if (AppState.darkMode) SphereSurface else Color(0xF5FFFFFF),
            focusedIndicatorColor = Color.Transparent,
            unfocusedIndicatorColor = Color.Transparent
        )
    )
}

@Composable
private fun HomeKpi(label: String, value: String, modifier: Modifier = Modifier, art: String = "", onClick: (() -> Unit)? = null) {
    GlassPanel(modifier,onClick=onClick) {
        Column(Modifier.fillMaxWidth(),horizontalAlignment=Alignment.CenterHorizontally) {
            if (art.isNotBlank()) EditorWebsiteSvg(art,label,Modifier.size(30.dp))
            Text(value, color = WebsiteColors.Plum, fontSize = if (art.isNotBlank()) 16.sp else 22.sp, fontWeight = FontWeight.ExtraBold, maxLines=1)
            Text(label, color = WebsiteColors.Muted, fontSize = 11.sp, maxLines = 2,textAlign=TextAlign.Center)
        }
    }
}

internal val nativeActiveStatuses = setOf("open","negotiating","payment-pending","in-progress","delivered","disputed","team_review")
internal fun Job.homeActive() = !expired && status in nativeActiveStatuses
private data class ClientHomeState(val jobs: List<Job>,val actions: Map<String,String>,val phases: Map<String,String>)

private suspend fun loadClientHomeState(me: Profile): ClientHomeState {
    val jobs = Repo.myClientJobs()
    val openIds = jobs.filter { it.status == "open" && !it.expired }.map { it.id }
    val bids = mutableMapOf<String,Int>()
    openIds.chunked(100).forEach { ids ->
        val rows = Api.select("sp_applications?job_id=in.(${ids.joinToString(",")})&select=job_id")
        rows.mapObjects { it.str("job_id") }.forEach { id -> bids[id] = (bids[id] ?: 0) + 1 }
    }
    val work = mutableMapOf<String,org.json.JSONObject>()
    jobs.filter { it.assignedEditor.isNotBlank() }.map { it.id }.chunked(100).forEach { ids ->
        Api.select("sp_project_work?job_id=in.(${ids.joinToString(",")})&select=job_id,phase,pending_extension_hours").mapObjects { it }.forEach { work[it.str("job_id")] = it }
    }
    val actions = jobs.mapNotNull { j ->
        val w = work[j.id]
        val action = when {
            j.expired -> ""
            j.status == "open" && (bids[j.id] ?: 0) > 0 -> "${bids[j.id]} bid(s) received — choose an editor"
            j.status == "negotiating" && j.proposedBy.isNotBlank() && j.proposedBy != me.id -> "The editor sent a price — reply"
            j.status == "payment-pending" -> "Pay to start the work"
            j.status == "delivered" && j.reviewState !in listOf("disputed","team_review") -> "Watch the final video — review the project"
            j.status == "in-progress" && (w?.optInt("pending_extension_hours") ?: 0) > 0 -> "The editor asked for more time — reply"
            j.status == "in-progress" && w?.str("phase") == "preview" -> "Preview is ready — have a look"
            else -> ""
        }
        if (action.isBlank()) null else j.id to action
    }.toMap()
    return ClientHomeState(jobs,actions,work.mapValues { it.value.str("phase") })
}

@Composable
private fun ClientHome(nav: NavHostController, me: Profile) {
    val loaded = load(me.id) { loadClientHomeState(me) }
    val data = loaded.data
    val jobs = data?.jobs.orEmpty()
    val active = jobs.count { it.homeActive() }
    var expanded by remember(me.id) { mutableStateOf(Api.getPref("sp_empty_min_" + me.id) != "1") }
    var showNeeds by remember(me.id) { mutableStateOf(true) }
    WebsitePremium { nav.go("premium") }
    GlassPanel(Modifier.fillMaxWidth()) {
        Row(verticalAlignment=Alignment.CenterVertically) {
            Avatar(me.avatarUrl, me.name, 49.dp)
            Spacer(Modifier.width(11.dp))
            Column(Modifier.weight(1f)) {
                Text("Hi, ${me.firstName} 👋",fontSize=18.sp,fontWeight=FontWeight.ExtraBold,color=WebsiteColors.Plum)
                MutedText(when { loaded.error != null -> "Couldn't load your projects. Try refreshing."; data == null -> "Loading your projects…"; jobs.isEmpty() -> "Welcome to Sphere"; active>0 -> "Here is how your projects are going"; else -> "All your projects are finished" },12)
            }
        }
    }
    if(data != null && jobs.isNotEmpty()) {
        val tracked = jobs.firstOrNull { it.assignedEditor.isNotBlank() && it.status in listOf("negotiating","payment-pending","in-progress","delivered") }
        if (tracked != null) {
            val phase = data.phases[tracked.id].orEmpty()
            val step = when { tracked.status == "delivered" -> 4; phase.contains("revision",true) -> 3; phase == "preview" -> 2; tracked.status == "in-progress" -> 1; else -> 0 }
            Spacer(Modifier.height(8.dp))
            GlassPanel(Modifier.fillMaxWidth(),onClick={nav.go("project/${tracked.id}")}) {
                Row(verticalAlignment=Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) { Text("Project Progress",fontWeight=FontWeight.Bold); MutedText(tracked.title.ifBlank { tracked.category },12) }
                    TextButton(onClick={nav.go("project/${tracked.id}")}) { Text("View") }
                }
                Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(3.dp)) {
                    listOf("Accepted","Editing","Preview","Revision","Delivered").forEachIndexed { index,label ->
                        Column(Modifier.weight(1f),horizontalAlignment=Alignment.CenterHorizontally) {
                            Box(Modifier.fillMaxWidth().height(5.dp).clip(RoundedCornerShape(4.dp)).background(if(index<=step) Blue else BlueSoft))
                            Spacer(Modifier.height(6.dp)); Text(label,fontSize=9.sp,maxLines=1,color=WebsiteColors.Plum)
                        }
                    }
                }
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(7.dp)) {
            HomeKpi("Active",active.toString(),Modifier.weight(1f),onClick={nav.go("jobs?tab=active")})
            HomeKpi("Need you",data.actions.size.toString(),Modifier.weight(1f),onClick={nav.go("jobs?tab=active")})
            HomeKpi("Completed",jobs.count { it.status in listOf("approved","closed") }.toString(),Modifier.weight(1f),onClick={nav.go("jobs?tab=history")})
        }
    }
    WebsiteSectionTitle("Explore",onAll={nav.go("editors")})
    WebsiteExploreRow { route -> nav.go(route) }
    Spacer(Modifier.height(12.dp))
    WebsiteToolGrid { route -> nav.go(route) }
    Spacer(Modifier.height(12.dp))
    WebsiteServiceGrid { route -> nav.go(route) }
    when {
        loaded.error != null -> ErrorBox(loaded.error) { loaded.reload() }
        data == null -> Loading()
        jobs.isEmpty() -> {
            Spacer(Modifier.height(10.dp))
            GlassPanel(Modifier.fillMaxWidth()) {
                Row(verticalAlignment=Alignment.CenterVertically) {
                    Text("Get started",fontSize=18.sp,fontWeight=FontWeight.ExtraBold,modifier=Modifier.weight(1f),color=WebsiteColors.Plum)
                    IconButton(onClick={expanded=!expanded; Api.setPref("sp_empty_min_" + me.id,if(expanded) "0" else "1")},modifier=Modifier.size(60.dp)) {
                        Icon(Icons.AutoMirrored.Filled.ArrowForward,if(expanded) "Hide get started" else "Show get started",modifier=Modifier.size(41.dp).then(if(expanded) Modifier.rotate(-90f) else Modifier),tint=Blue)
                    }
                }
                if(expanded) {
                    Text("No projects yet",fontWeight=FontWeight.Bold)
                    MutedText("Your first project is one step away. Post a job, or find an editor you like and hire them directly.")
                    PrimaryButton("Post a job") { nav.go("postJob") }
                    SecondaryButton("Browse editors") { nav.go("editors") }
                }
            }
        }
        else -> {
            val needs = jobs.filter { it.id in data.actions }
            val recent = jobs.filter { it.id !in data.actions && !it.expired && it.status !in listOf("expired","cancelled") }
            if(needs.isNotEmpty()) {
                Row(verticalAlignment=Alignment.CenterVertically) {
                    Text("Needs your action",fontSize=18.sp,fontWeight=FontWeight.Bold,modifier=Modifier.weight(1f))
                    TextButton(onClick={showNeeds=!showNeeds}) { Text(if(showNeeds) "−" else "+") }
                }
                if(showNeeds) needs.forEach { j -> JobCardUi(j,{nav.go("project/${j.id}")},data.actions[j.id].orEmpty()) }
            }
            if(recent.isNotEmpty()) {
                WebsiteSectionTitle("Recent projects",onAll={nav.go("jobs")})
                recent.forEach { j -> JobCard(j) { nav.go("project/${j.id}") } }
            }
        }
    }
    WebsiteSearchBar(nav)
    if(me.role=="admin") CardBox(onClick={nav.go("profile")},border=Orange) { Text("Admin account",fontWeight=FontWeight.Bold) }
    SupportCard()
    Spacer(Modifier.height(20.dp))
}

@Composable
private fun EditorHome(nav: NavHostController, me: Profile) {
    val promo = load(me.id) { fetchNativeEditorOffer() }
    val open = load(me.id) { Repo.openJobs() }
    val mine = load(me.id) { Repo.myEditorJobs() }
    val active = mine.data.orEmpty().filter { it.status in listOf("negotiating","payment-pending","in-progress","delivered") }
    var workFilter by remember(me.id) { mutableStateOf("All") }
    NativeEditorOfferBanner(if (!me.verified) promo.data else null, nav)
    WebsiteWelcome(me, "Find work and manage your creative projects")
    WebsiteSearchBar(nav, editor = true)
    if (me.role == "admin") {
        CardBox(onClick = { nav.go("profile") }, border = Blue) {
            Text("🛡️ Admin · Editor mode", fontWeight = FontWeight.Bold)
            MutedText("You can bid on work. Switch back from Profile.",12)
        }
    } else {
        GlassPanel(Modifier.fillMaxWidth(),onClick={nav.go("verification")}) {
            Row(verticalAlignment=Alignment.CenterVertically) {
                EditorWebsiteSvg("verification","Verification",Modifier.size(60.dp))
                Spacer(Modifier.width(12.dp))
                Column {
                    Text(if(me.verified) "Verified editor" else "Verification pending",
                        fontSize=16.sp,fontWeight=FontWeight.ExtraBold,color=WebsiteColors.Plum)
                    Text(if(me.verified) "✔ ${me.code} · View status" else
                        (if (promo.data?.isFree == true) "🎉 First 50 editors · ₹29 FREE · Send promo video + screenshot"
                         else if (promo.data == null) "Checking verification offer…"
                         else "${Config.FREE_WORKS} paid works free, then ✔ tick (₹${Config.VERIFY_FEE})"),
                        fontSize=12.sp,color=WebsiteColors.Muted)
                }
            }
        }
    }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        HomeKpi("Available Jobs", open.data?.size?.toString() ?: "—", Modifier.weight(1f),"available-jobs") { nav.go("jobs?tab=available") }
        HomeKpi("Active Projects", if(mine.data == null) "—" else active.size.toString(), Modifier.weight(1f),"active-projects") { nav.go("jobs?tab=mine") }
        HomeKpi("Earned on Sphere", mine.data?.filter { it.status in listOf("approved","closed") }?.sumOf { it.editorAmount ?: editorShare(it.finalAmount) }?.let { money(it) } ?: "—", Modifier.weight(1f),"earnings") { nav.go("earnings") }
    }
    if(active.isNotEmpty()) {
        WebsiteSectionTitle("Your active work",onAll={nav.go("jobs?tab=mine")})
        active.take(3).forEach { j -> JobCard(j) { nav.go("project/${j.id}") } }
    }
    EditorShortcutGrid(nav)
    Spacer(Modifier.height(12.dp))
    GlassPanel(Modifier.fillMaxWidth(),onClick={nav.go("ai")}) {
        Row(verticalAlignment=Alignment.CenterVertically) {
            WebsiteArt(R.drawable.explore_ai,"Sphere AI",Modifier.size(48.dp))
            Spacer(Modifier.width(10.dp))
            Column(Modifier.weight(1f)) {
                Text("Sphere AI for Editors",fontWeight=FontWeight.Bold)
                MutedText("Video ideas, hooks, bids, captions and client replies",11)
            }
            Icon(Icons.AutoMirrored.Filled.ArrowForward,null,tint=Blue)
        }
    }
    WebsiteSectionTitle("Explore Categories",onAll={nav.go("jobs?tab=available")})
    val cats = listOf(
        Triple("Vlog Editing",R.drawable.category_vlog,""),
        Triple("Cinematic",R.drawable.category_cinematic,""),
        Triple("Gaming Edits",R.drawable.category_gaming,""),
        Triple("Reels & Shorts",R.drawable.category_reels,""),
        Triple("Podcast Editing",R.drawable.category_podcast,""),
        Triple("Color Grading & VFX",R.drawable.category_color,""),
        Triple("Motion Graphics",R.drawable.category_motion,""),
        Triple("Ads & Commercial",R.drawable.category_ads,""),
        Triple("AI Video Editor",0,"ai-video-editor")
    )
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
        horizontalArrangement=Arrangement.spacedBy(9.dp)
    ) {
        cats.forEach { (label,art,svg) ->
            Column(Modifier.width(84.dp).clip(RoundedCornerShape(17.dp))
                .background(if (AppState.darkMode) SphereSurface else Color(0xFF43305C)).clickable { workFilter = label },horizontalAlignment=Alignment.CenterHorizontally) {
                if(svg.isNotBlank())
                    EditorWebsiteSvg(svg,label,Modifier.fillMaxWidth().height(77.dp))
                else
                    WebsiteArt(art,label,Modifier.fillMaxWidth().aspectRatio(1f),ContentScale.Crop)
                Text(label,fontSize=10.sp,lineHeight=12.sp,fontWeight=FontWeight.SemiBold,
                    maxLines=2,overflow=TextOverflow.Ellipsis,color=Color.White,
                    textAlign=TextAlign.Center,modifier=Modifier.padding(4.dp))
            }
        }
    }
    WebsiteSectionTitle("Available Work",onAll={nav.go("jobs")})
    when {
        open.error != null -> ErrorBox(open.error) { open.reload() }
        open.data == null -> Loading()
        else -> WorkList(me, open.data, selectedFilter = workFilter, onFilterChange = { workFilter = it }, maxItems = 12) { j -> nav.go("project/${j.id}") }
    }
    if(mine.error != null) ErrorBox(mine.error) { mine.reload() }
    val negotiating = active.filter { it.status == "negotiating" }
    if(negotiating.isNotEmpty()) {
        WebsiteSectionTitle("Active Negotiations")
        negotiating.forEach { j -> JobCard(j) { nav.go("project/${j.id}") } }
    }
    SupportCard()
    Spacer(Modifier.height(16.dp))
}

@Composable
fun JobCard(j: Job, onClick: () -> Unit) = JobCardUi(j, onClick)

@Composable
fun JobCardUi(j: Job, onClick: () -> Unit, action: String = "") {
    CardBox(onClick = onClick) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(j.title.ifBlank { j.category }, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
            StatusChip(j.status, j.expired)
        }
        if(action.isNotBlank()) Text(action,color=Orange,fontSize=12.sp,fontWeight=FontWeight.SemiBold)
        if (j.language.isNotBlank()) MutedText("🗣 ${j.language}", 12)
        Text(j.description, color = Muted, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(vertical = 4.dp))
        Text(
            "Budget ${money(j.finalAmount)}" + (if (j.deadline.isNotBlank()) " • Due ${prettyDate(j.deadline)}" else ""),
            fontSize = 13.sp, fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
fun EditorCard(e: Profile, onClick: () -> Unit) {
    CardBox(onClick = onClick) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Avatar(e.avatarUrl, e.name, 52.dp)
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(e.name, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    Spacer(Modifier.width(6.dp))
                    if (e.verified) VerifiedBadge(e.code)
                }
                MutedText("${e.categoriesLabel} · ${e.experience ?: 0} yrs exp", 12)
                Text(if (e.reviews > 0) "⭐ ${e.rating} (${e.reviews})" else "New editor", fontSize = 12.sp)
            }
            if (e.price.isNotBlank()) Text("₹${e.price}", color = Blue, fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
fun EditorsScreen(nav: NavHostController, initialCategory: String?) {
    var cat by remember { mutableStateOf(initialCategory ?: "") }
    Page("Verified editors", onBack = { nav.popBackStack() }) {
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            FilterChip(selected = cat.isBlank(), onClick = { cat = "" }, label = { Text("All") })
            Config.CATEGORIES.forEach { c -> FilterChip(selected = cat == c, onClick = { cat = c }, label = { Text(c) }) }
        }
        Spacer(Modifier.height(6.dp))
        val eds = load(cat) { Repo.verifiedEditors(cat.ifBlank { null }) }
        when {
            eds.error != null -> ErrorBox(eds.error) { eds.reload() }
            eds.data == null -> Loading()
            eds.data.isEmpty() -> MutedText("No verified editors in this category yet. Post a job — new editors will apply.")
            else -> eds.data.chunked(2).forEach { pair ->
                Row(Modifier.fillMaxWidth().padding(vertical=4.dp),horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                    pair.forEach { e ->
                        GlassPanel(Modifier.weight(1f),onClick={nav.go("editor/${e.id}")}) {
                            Column(Modifier.fillMaxWidth(),horizontalAlignment=Alignment.CenterHorizontally) {
                                Avatar(e.avatarUrl,e.name,62.dp)
                                Text(e.name,fontWeight=FontWeight.Bold,maxLines=2,textAlign=TextAlign.Center,overflow=TextOverflow.Ellipsis)
                                if(e.verified) VerifiedBadge(e.code)
                                Text(e.categoriesLabel,fontSize=11.sp,maxLines=3,textAlign=TextAlign.Center,color=Muted,overflow=TextOverflow.Ellipsis)
                                MutedText(if(e.reviews>0) "⭐ ${e.rating} (${e.reviews})" else "New editor",11)
                                if(e.price.isNotBlank()) Text("₹${e.price}",color=Blue,fontWeight=FontWeight.Bold)
                            }
                        }
                    }
                    if(pair.size==1) Spacer(Modifier.weight(1f))
                }
            }
        }
    }
}

@Composable
fun EditorProfileScreen(nav: NavHostController, id: String) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val ed = load(id) { Repo.profile(id) }
    var saved by remember { mutableStateOf(false) }
    LaunchedEffect(id) { try { saved = Repo.isSaved(id) } catch (e: Exception) { } }
    Page("Editor", onBack = { nav.popBackStack() }, actions = {
        if (AppState.clientSide) IconButton(onClick = {
            scope.launch {
                try { Repo.setSaved(id, !saved); saved = !saved } catch (e: Exception) { toast(ctx, e.message ?: "Could not save") }
            }
        }) { Icon(if (saved) Icons.Filled.Favorite else Icons.Filled.FavoriteBorder, "Save", tint = if (saved) Danger else Muted) }
    }) {
        val e = ed.data
        when {
            ed.error != null -> ErrorBox(ed.error) { ed.reload() }
            e == null -> Loading()
            else -> {
                Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
                    Avatar(e.avatarUrl, e.name, 88.dp)
                    Spacer(Modifier.height(8.dp))
                    Text(e.name, fontSize = 22.sp, fontWeight = FontWeight.ExtraBold)
                    if (e.verified) VerifiedBadge(e.code)
                    MutedText("${e.categoriesLabel} · ${e.experience ?: 0} years experience")
                    MutedText("🗣 ${e.languagesLabel}", 12)
                    Text(if (e.reviews > 0) "⭐ ${e.rating} · ${e.reviews} reviews" else "New editor — no reviews yet", fontSize = 13.sp)
                }
                CardBox {
                    KeyValue("Starting price", if (e.price.isBlank()) "-" else "₹${e.price} / video")
                    KeyValue("Skills", e.skills.joinToString(", ").ifBlank { "-" })
                    if (e.sample.startsWith("http")) TextButton(onClick = { openUrl(ctx, e.sample) }) { Text("▶ Watch sample video") }
                    if (e.portfolio.startsWith("http")) TextButton(onClick = { openUrl(ctx, e.portfolio) }) { Text("📂 Open portfolio") }
                }
                if (AppState.clientSide && e.id != AppState.me?.id) {
                    PrimaryButton("Hire ${e.firstName}") { nav.go("postJob?editor=${e.id}") }
                    SecondaryButton("💬 Chat") { nav.go("chat/${e.id}") }
                }
            }
        }
    }
}

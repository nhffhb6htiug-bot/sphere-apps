@file:OptIn(ExperimentalMaterial3Api::class)

package com.syahifilms.sphere.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.navigation.NavHostController
import com.syahifilms.sphere.data.*
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private fun timeOf(iso: String): String = try {
    val t = java.time.OffsetDateTime.parse(iso).atZoneSameInstant(java.time.ZoneId.of("Asia/Kolkata"))
    val h = t.hour % 12; "${if (h == 0) 12 else h}:${t.minute.toString().padStart(2, '0')} ${if (t.hour < 12) "am" else "pm"}"
} catch (e: Exception) { "" }

private fun dayOf(iso: String): String = try {
    val d = java.time.OffsetDateTime.parse(iso).atZoneSameInstant(java.time.ZoneId.of("Asia/Kolkata")).toLocalDate()
    val today = java.time.LocalDate.now(java.time.ZoneId.of("Asia/Kolkata"))
    when (d) { today -> "Today"; today.minusDays(1) -> "Yesterday"; else -> prettyDate(d.toString()) }
} catch (e: Exception) { "" }

private fun roleLine(p: Profile?): String = when {
    p == null -> ""
    p.role == "admin" -> "Sphere team"
    p.role == "editor" -> if (p.verified) "Editor · ✔ ${p.code}" else "Editor"
    else -> "Client"
}

@Composable
private fun Ticks(m: ChatMessage, onDark: Boolean) {
    val (t, c) = when {
        m.readAt.isNotBlank() -> "✓✓" to Color(0xFF7EE3FF)
        m.deliveredAt.isNotBlank() -> "✓✓" to (if (onDark) Color.White.copy(alpha = 0.75f) else Muted)
        else -> "✓" to (if (onDark) Color.White.copy(alpha = 0.75f) else Muted)
    }
    Text(t, color = c, fontSize = 11.sp, fontWeight = FontWeight.Bold, letterSpacing = (-2).sp, modifier = Modifier.padding(start = 3.dp))
}

@Composable
fun ChatsScreen(nav: NavHostController) {
    val data = load(Unit) {
        val convs = Repo.conversations()
        Repo.markDelivered()
        Triple(convs, Repo.profilesByIds(convs.map { it.otherId }), Repo.unreadByUser())
    }
    val meId = AppState.me?.id ?: ""
    var query by remember { mutableStateOf("") }
    Page("Messages", bottomBar = { MainBottomBar(nav, "chats") }) {
        Field(query, { query = it.take(100) }, "Search chats", "Name or recent message")
        SupportCard()
        val d = data.data
        when {
            data.error != null -> ErrorBox(data.error) { data.reload() }
            d == null -> Loading()
            d.first.isEmpty() -> MutedText("No conversations yet. Open an editor's profile or a project to start chatting.")
            else -> d.first.filter { c -> query.isBlank() || d.second[c.otherId]?.name?.contains(query, true) == true || c.last.preview.contains(query, true) }.forEach { c ->
                val p = d.second[c.otherId]
                val unread = d.third[c.otherId] ?: 0
                CardBox(onClick = { nav.go("chat/${c.otherId}") }) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Avatar(p?.avatarUrl ?: "", p?.name ?: "User", 46.dp)
                        Spacer(Modifier.width(10.dp))
                        Column(Modifier.weight(1f)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(p?.name ?: "User", fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                                Text(timeOf(c.last.createdAt), fontSize = 11.sp, color = if (unread > 0) Color(0xFF25D366) else Muted)
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                if (c.last.senderId == meId) Ticks(c.last, false)
                                Text(c.last.preview, color = Muted, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f).padding(start = 4.dp))
                                if (unread > 0) Text("$unread", color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Bold,
                                    modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(Color(0xFF25D366)).padding(horizontal = 7.dp, vertical = 2.dp))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
fun ChatScreen(nav: NavHostController, otherId: String) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val me = AppState.me ?: return
    var other by remember { mutableStateOf<Profile?>(null) }
    var messages by remember { mutableStateOf<List<ChatMessage>>(emptyList()) }
    var text by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    val listState = rememberLazyListState()
    var menuOpen by remember { mutableStateOf(false) }
    var infoOpen by remember { mutableStateOf(false) }
    var confirmClear by remember { mutableStateOf(false) }
    var confirmBlock by remember { mutableStateOf(false) }
    var blocked by remember(otherId) { mutableStateOf(false) }
    var blockKnown by remember(otherId) { mutableStateOf(false) }
    var searchOpen by remember(otherId) { mutableStateOf(false) }
    var searchQuery by remember(otherId) { mutableStateOf("") }
    var threadError by remember(otherId) { mutableStateOf<String?>(null) }
    var initialLoad by remember(otherId) { mutableStateOf(true) }
    var seen by remember(me.id, otherId) { mutableStateOf("") }
    var pending by remember(me.id, otherId) { mutableStateOf<List<PendingText>>(emptyList()) }
    var outboxReady by remember(me.id, otherId) { mutableStateOf(false) }
    fun savePending(rows: List<PendingText>) {
        NativeOutbox.write(me.id, otherId, rows)
        pending = rows
    }
    LaunchedEffect(me.id, otherId) {
        try { pending = NativeOutbox.read(me.id, otherId); outboxReady = true }
        catch (_: Exception) { toast(ctx, "Could not restore encrypted pending messages. Text sending is paused.") }
    }
    LaunchedEffect(me.id, otherId) {
        while(Api.userId == me.id) {
            try { seen = Repo.lastSeen(otherId) }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { seen = "" }
            delay(30000)
        }
    }
    LaunchedEffect(me.id, otherId, outboxReady, pending, blockKnown, blocked) {
        if(!outboxReady || !blockKnown || blocked || Api.userId != me.id) return@LaunchedEffect
        val next = pending.firstOrNull { !it.failed } ?: return@LaunchedEffect
        while(Api.userId == me.id) {
            try {
                Repo.sendMessage(me, otherId, next.text, next.id)
                savePending(pending.filterNot { it.id == next.id })
                try { messages = Repo.thread(otherId) } catch (_: Exception) { }
                return@LaunchedEffect
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                val transient = e is java.io.IOException || (e is ApiException && (e.status >= 500 || e.status == 429))
                if(!transient) {
                    savePending(pending.map { if(it.id == next.id) it.copy(failed = true) else it })
                    toast(ctx, "Message not sent. Check access before retrying.")
                    return@LaunchedEffect
                }
                delay(10000)
            }
        }
    }
    val matches = remember(messages, searchQuery) {
        val q = searchQuery.trim()
        if (q.isBlank()) emptyList() else messages.indices.filter { messages[it].preview.contains(q, ignoreCase = true) }
    }
    LaunchedEffect(searchQuery, matches.firstOrNull()) {
        if (searchOpen && matches.isNotEmpty()) listState.animateScrollToItem(matches.first())
    }

    val pickMedia = androidx.activity.compose.rememberLauncherForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia()
    ) { uri ->
        if (uri != null) scope.launch {
            sending = true
            try {
                val mime = ctx.contentResolver.getType(uri) ?: "image/jpeg"
                // A photo picker can return a very large video. Reject it while reading
                // instead of loading the entire file into memory before checking the size.
                val bytes = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    ctx.contentResolver.openInputStream(uri)?.use { input ->
                        val maxMediaBytes = 50L * 1024 * 1024
                        val output = java.io.ByteArrayOutputStream()
                        val buffer = ByteArray(16 * 1024)
                        var bytesRead = 0L
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            bytesRead += count
                            if (bytesRead > maxMediaBytes) {
                                throw ApiException(400, "File is bigger than 50 MB. Share big videos as a Google Drive link.")
                            }
                            output.write(buffer, 0, count)
                        }
                        output.toByteArray()
                    }
                } ?: throw ApiException(400, "Could not read the file")
                val caption = text.trim()
                Repo.sendMedia(me, otherId, bytes, mime, caption)
                // Preserve the caption if uploading fails or the user types more text.
                if (text.trim() == caption) text = ""
                // A refresh error after a successful send is NOT an upload failure.
                try { messages = Repo.thread(otherId) } catch (_: Exception) { }
            } catch (e: Exception) { toast(ctx, e.message ?: "Upload failed") }
            sending = false
        }
    }

    LaunchedEffect(otherId) {
        try { other = Repo.profile(otherId) } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        while (true) {
            try {
                blocked = Repo.iBlocked(otherId)
                blockKnown = true
                val previousLast = messages.lastOrNull()?.id
                val nearEnd = initialLoad || (listState.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: -1) >= messages.lastIndex - 1
                val fresh = Repo.thread(otherId)
                messages = fresh
                threadError = null
                initialLoad = false
                if (!searchOpen && nearEnd && fresh.isNotEmpty() && previousLast != fresh.last().id) {
                    listState.scrollToItem(fresh.lastIndex)
                }
                Repo.markRead(otherId)
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { threadError = "Unable to refresh messages. Retrying…" }
            delay(4000)
        }
    }

    Scaffold(
        containerColor = Bg,
        topBar = {
            TopAppBar(
                navigationIcon = { IconButton(onClick = { nav.popBackStack() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = Color.White) } },
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.clickable { infoOpen = true }) {
                        Avatar(other?.avatarUrl ?: "", other?.name ?: "Chat", 38.dp)
                        Spacer(Modifier.width(10.dp))
                        Column {
                            Text(other?.name ?: "Chat", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(if(seen.isBlank() || blocked) roleLine(other) else "Last seen ${dayOf(seen).lowercase()} at ${timeOf(seen)}", color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp)
                        }
                    }
                },
                actions = {
                    Box {
                        IconButton(onClick = { menuOpen = true }) { Text("⋮", color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold) }
                        DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                            DropdownMenuItem(text = { Text("🔎 Search messages") }, onClick = { menuOpen = false; searchOpen = !searchOpen; if (!searchOpen) searchQuery = "" })
                            DropdownMenuItem(text = { Text("👤 View info") }, onClick = { menuOpen = false; infoOpen = true })
                            DropdownMenuItem(text = { Text("🧹 Clear chat") }, onClick = { menuOpen = false; confirmClear = true })
                            DropdownMenuItem(text = { Text(if (blocked) "✅ Unblock" else "🚫 Block", color = Danger) }, onClick = { menuOpen = false; confirmBlock = true })
                            DropdownMenuItem(text = { Text("🚩 Report", color = Danger) }, onClick = { menuOpen = false; nav.go("report") })
                            DropdownMenuItem(text = { Text("🆘 Help") }, onClick = { menuOpen = false; nav.go("support") })
                        }
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = SphereActionFill)
            )
        },
        bottomBar = {
            if (!blockKnown) {
                Box(Modifier.fillMaxWidth().background(SphereSurface).navigationBarsPadding().padding(16.dp), contentAlignment = Alignment.Center) { Text("Checking chat access…", color = Muted) }
            } else if (blocked) {
                Box(Modifier.fillMaxWidth().background(SphereSurface).navigationBarsPadding().clickable { confirmBlock = true }.padding(16.dp), contentAlignment = Alignment.Center) {
                    Text("You blocked this contact. Tap to unblock.", color = Muted, fontSize = 13.sp)
                }
            } else Row(
                Modifier.fillMaxWidth().background(SphereSurface).navigationBarsPadding().imePadding().padding(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                IconButton(enabled = !sending, onClick = {
                    pickMedia.launch(androidx.activity.result.PickVisualMediaRequest(
                        androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                }) { Text("📎", fontSize = 20.sp) }
                OutlinedTextField(
                    value = text, onValueChange = { text = it.take(2000) },
                    placeholder = { Text(if (sending) "Sending…" else "Type a message…") },
                    modifier = Modifier.weight(1f), shape = RoundedCornerShape(24.dp), maxLines = 4
                )
                IconButton(enabled = !sending && outboxReady && text.isNotBlank() && pending.size < 100, onClick = {
                    val t = text.trim()
                    try {
                        savePending(pending + NativeOutbox.newMessage(t))
                        if (text.trim() == t) text = ""
                        // Refresh after the queue commits; the encrypted entry survives network failure.
                        scope.launch { try { messages = Repo.thread(otherId) } catch (_: Exception) { } }
                    } catch (_: Exception) { toast(ctx, "Could not save pending message. Your text has been kept.") }
                }) { Icon(Icons.AutoMirrored.Filled.Send, "Send", tint = Blue) }
            }
        }
    ) { pad ->
        Column(Modifier.padding(pad).fillMaxSize()) {
        if (searchOpen) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(value = searchQuery, onValueChange = { searchQuery = it.take(200) }, singleLine = true,
                    label = { Text("Search messages") }, modifier = Modifier.weight(1f))
                TextButton(onClick = { searchOpen = false; searchQuery = "" }) { Text("Close") }
            }
            if (searchQuery.isNotBlank()) Text("${matches.size} matches in loaded messages", modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp), color = Muted, fontSize = 12.sp)
        }
        if (threadError != null) Text(threadError.orEmpty(), color = Muted, modifier = Modifier.padding(8.dp), fontSize = 12.sp)
        if (initialLoad && threadError == null) LinearProgressIndicator(Modifier.fillMaxWidth())
        if(pending.isNotEmpty()) {
            CardBox {
                Text("${pending.size} pending message(s)", fontWeight = FontWeight.Bold)
                pending.take(5).forEach { item ->
                    Row(Modifier.fillMaxWidth(), verticalAlignment=Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(item.text, maxLines=2, overflow=TextOverflow.Ellipsis, fontSize=12.sp)
                            MutedText(if(item.failed) "Not sent" else "Queued — retries while chat is open", 11)
                        }
                        if(item.failed) TextButton(onClick={ try { savePending(pending.map { if(it.id==item.id) it.copy(failed=false) else it }) } catch(_:Exception) { toast(ctx,"Could not retry") } }) { Text("Retry") }
                        if(item.failed) TextButton(onClick={ try { savePending(pending.filterNot { it.id==item.id }) } catch(_:Exception) { toast(ctx,"Could not discard") } }) { Text("Discard") }
                    }
                }
            }
        }
        LazyColumn(
            state = listState,
            modifier = Modifier.weight(1f).fillMaxWidth().padding(horizontal = 12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
            contentPadding = PaddingValues(vertical = 10.dp)
        ) {
            itemsIndexed(messages, key = { _, m -> m.id }) { i, m ->
                val mine = m.senderId == me.id
                val day = dayOf(m.createdAt)
                if (i == 0 || dayOf(messages[i - 1].createdAt) != day) {
                    Box(Modifier.fillMaxWidth().padding(vertical = 6.dp), contentAlignment = Alignment.Center) {
                        Text(day, fontSize = 11.sp, fontWeight = FontWeight.Bold, color = if (AppState.darkMode) Muted else Color(0xFF4B5563),
                            modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(if (AppState.darkMode) BlueSoft else Color(0xFFDFE6FB)).padding(horizontal = 10.dp, vertical = 4.dp))
                    }
                }
                Box(Modifier.fillMaxWidth(), contentAlignment = if (mine) Alignment.CenterEnd else Alignment.CenterStart) {
                    Column(
                        Modifier.widthIn(max = 290.dp).clip(RoundedCornerShape(16.dp))
                            .background(if (mine) SphereActionFill else SphereSurface)
                            .then(if (i in matches && searchOpen) Modifier.border(2.dp, Blue, RoundedCornerShape(16.dp)) else Modifier)
                            .padding(horizontal = 10.dp, vertical = 7.dp)
                    ) {
                        if (m.mediaPath.isNotBlank() && m.mediaType in listOf("image", "video", "audio")) {
                            val mime = when (m.mediaType) { "image" -> "image/jpeg"; "video" -> "video/mp4"; else -> "audio/mpeg" }
                            PrivateMediaPreview("sphere-chat", m.mediaPath, when (m.mediaType) { "image" -> "Open photo"; "video" -> "Play video"; else -> "Play voice message" }, mime)
                        }
                        if (m.text.isNotBlank()) Text(m.text, color = if (mine) Color.White else WebsiteColors.Plum)
                        Row(Modifier.align(Alignment.End), verticalAlignment = Alignment.CenterVertically) {
                            Text(timeOf(m.createdAt), fontSize = 10.sp, color = if (mine) Color.White.copy(alpha = 0.75f) else Muted)
                            if (mine) Ticks(m, true)
                        }
                    }
                }
            }
        }
        }
    }
    if (infoOpen) AlertDialog(
        onDismissRequest = { infoOpen = false },
        title = { Text(other?.name ?: "Contact") },
        text = { Column { Text(roleLine(other), color = Muted); if (other?.role == "editor" && other?.verified == true) Text("Tap below to see the full profile.", fontSize = 13.sp) } },
        confirmButton = {
            if (other?.role == "editor" && other?.verified == true) TextButton(onClick = { infoOpen = false; nav.go("editor/$otherId") }) { Text("View full profile") }
            else TextButton(onClick = { infoOpen = false }) { Text("OK") }
        },
        dismissButton = { TextButton(onClick = { infoOpen = false }) { Text("Close") } }
    )
    if (confirmClear) AlertDialog(
        onDismissRequest = { confirmClear = false },
        title = { Text("Clear this chat?") },
        text = { Text("Messages are removed only for you.") },
        confirmButton = { TextButton(onClick = { confirmClear = false; scope.launch {
            try { Repo.clearChat(otherId); messages = Repo.thread(otherId) } catch (e: Exception) { toast(ctx, e.message ?: "Could not clear") } } }) { Text("Clear") } },
        dismissButton = { TextButton(onClick = { confirmClear = false }) { Text("Cancel") } }
    )
    if (confirmBlock) AlertDialog(
        onDismissRequest = { confirmBlock = false },
        title = { Text(if (blocked) "Unblock ${other?.name ?: ""}?" else "Block ${other?.name ?: ""}?") },
        text = { Text(if (blocked) "You will be able to message each other again." else "They will not be able to message you, and you cannot message them.") },
        confirmButton = { TextButton(onClick = { confirmBlock = false; scope.launch {
            try { Repo.setBlocked(otherId, !blocked); blocked = !blocked } catch (e: Exception) { toast(ctx, e.message ?: "Could not update") } } }) {
            Text(if (blocked) "Unblock" else "Block", color = Danger) } },
        dismissButton = { TextButton(onClick = { confirmBlock = false }) { Text("Cancel") } }
    )
}

@Composable
fun NotificationsScreen(nav: NavHostController) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val me = AppState.me ?: return
    var tab by remember(me.id) { mutableStateOf("All") }
    var limit by remember { mutableIntStateOf(30) }
    val data = load(me.id, tab, limit) { Repo.notifications(tab, limit) }
    var busy by remember { mutableStateOf(false) }
    fun act(block: suspend () -> Unit) { scope.launch {
        busy = true
        try { block(); data.reload() } catch (e: Exception) { toast(ctx, e.message ?: "Could not update notification") }
        finally { busy = false }
    } }
    Page("Notifications", onBack = { nav.popBackStack() }) {
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            (listOf("All", "Unread", "Projects") + if (me.role == "admin") listOf("Admin") else emptyList()).forEach { name ->
                FilterChip(selected = tab == name, onClick = { tab = name; limit = 30 }, label = { Text(name) })
            }
        }
        TextButton(enabled = !busy, onClick = { act { Repo.markAllNoticesRead() } }) { Text("Mark all as read") }
        val list = data.data
        when {
            data.error != null -> ErrorBox(data.error) { data.reload() }
            list == null -> Loading()
            list.isEmpty() -> MutedText("No notifications in this section.")
            else -> {
                list.groupBy { it.createdAt.take(10) }.forEach { (day, entries) ->
                    SectionTitle(when (day) { todayIST() -> "Today"; java.time.LocalDate.parse(todayIST()).minusDays(1).toString() -> "Yesterday"; else -> prettyDate(day) })
                    entries.forEach { n ->
                        CardBox {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(if (n.read) "🔔" else "●", color = Blue, modifier = Modifier.padding(end = 10.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(n.title, fontWeight = FontWeight.Bold)
                                    Text(n.body, color = Muted, fontSize = 13.sp)
                                    if (n.important) Text("Important", fontSize = 11.sp, color = Danger)
                                }
                            }
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                TextButton(enabled = !busy, onClick = { act { Repo.markNoticeRead(n.id) } }) { Text(if (n.read) "Read" else "Mark read") }
                                if (n.jobId.matches(Regex("[0-9a-fA-F-]{36}"))) TextButton(enabled = !busy, onClick = {
                                    scope.launch { try { Repo.markNoticeRead(n.id) } catch (_: Exception) { }; nav.go("project/${n.jobId}") }
                                }) { Text("Open project") }
                                if (n.read || !n.important) TextButton(enabled = !busy, onClick = { act { Repo.clearNotice(n) } }) { Text("Clear") }
                            }
                        }
                    }
                }
                if (list.size >= limit && limit < 300) OutlinedButton(onClick = { limit += 30 }, modifier = Modifier.fillMaxWidth()) { Text("Load more") }
            }
        }
    }
}

@Composable
private fun MenuRow(emoji: String, title: String, sub: String = "", color: Color = WebsiteColors.Plum, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 5.dp).clip(RoundedCornerShape(16.dp)).background(SphereSurface)
            .clickable { onClick() }.padding(14.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(emoji, fontSize = 20.sp, modifier = Modifier.padding(end = 12.dp))
        Column(Modifier.weight(1f)) {
            Text(title, fontWeight = FontWeight.SemiBold, color = color)
            if (sub.isNotBlank()) Text(sub, color = Muted, fontSize = 12.sp)
        }
        Text("›", fontSize = 22.sp, color = Muted)
    }
}

@Composable
fun ProfileScreen(nav: NavHostController) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val me = AppState.me ?: return
    var confirmLogout by remember { mutableStateOf(false) }
    var confirmEditor by remember { mutableStateOf(false) }
    var editName by remember { mutableStateOf(false) }
    var newName by remember { mutableStateOf(me.name) }
    Page("Profile", bottomBar = { MainBottomBar(nav, "profile") }) {
        Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
            Avatar(me.avatarUrl, me.name, 84.dp)
            Spacer(Modifier.height(8.dp))
            Text(me.name, fontSize = 20.sp, fontWeight = FontWeight.ExtraBold)
            TextButton(onClick = { editName = true }) { Text("✏️ Edit name") }
            MutedText(me.email)
            MutedText(me.phone)
            if (me.role == "editor" || me.role == "admin") {
                Text(
                    if (AppState.editorSide) "Editor mode" else if (me.role == "admin") "Admin mode" else "Client mode",
                    color = Blue, fontWeight = FontWeight.Bold, fontSize = 12.sp,
                    modifier = Modifier.padding(top = 6.dp).clip(RoundedCornerShape(12.dp)).background(BlueSoft).padding(horizontal = 10.dp, vertical = 4.dp)
                )
                if (me.verified) MutedText("✔ ${me.code} · ${me.categoriesLabel}", 12)
            }
        }
        Spacer(Modifier.height(10.dp))
        if (me.role == "editor" && !me.verified) MenuRow("⏳", "Verification status", "Our team will call you to verify") { nav.go("verification") }
        if (me.role == "editor") MenuRow("✏️", "Edit editor details") { nav.go("editorDetails") }
        MenuRow("📁", "My projects") { nav.go("jobs") }
        MenuRow("🔔", "Notifications") { nav.go("notifications") }
        MenuRow("🆘", "Help, Support & Policies") { nav.go("support") }
        when (me.role) {
            "editor" -> if (AppState.editorSide)
                MenuRow("🔄", "Switch to Client", "Hire editors and post jobs", Blue) { AppState.switchMode(true); nav.resetTo("home") }
            else
                MenuRow("🔄", "Switch to Editor", "Find work and place bids", Blue) { AppState.switchMode(false); nav.resetTo("home") }
            "client" -> MenuRow("⭐", "Become an Editor", "Earn by editing videos on Sphere", Blue) { confirmEditor = true }
            "admin" -> {
                if (AppState.editorSide) {
                    MenuRow("✏️", "Editor details", "Your categories and languages") { nav.go("editorDetails") }
                    MenuRow("🔄", "Switch to Admin mode", "Back to hiring and the Admin Panel", Blue) { AppState.switchMode(true); nav.resetTo("home") }
                } else {
                    MenuRow("🔄", "Switch to Editor", "See available work and place bids", Blue) { AppState.switchMode(false); nav.resetTo("home") }
                }
                MenuRow("🛡️", "Admin Panel", "Overview, users and verification queues") { nav.go("adminNative") }
            }
        }
        MenuRow("🚪", "Logout", color = Danger) { confirmLogout = true }
    }
    if (confirmLogout) AlertDialog(
        onDismissRequest = { confirmLogout = false },
        title = { Text("Log out?") },
        confirmButton = { TextButton(onClick = { confirmLogout = false; scope.launch { Api.signOut(); AppState.me = null; nav.resetTo("welcome") } }) { Text("Log out") } },
        dismissButton = { TextButton(onClick = { confirmLogout = false }) { Text("Cancel") } }
    )
    if (editName) AlertDialog(
        onDismissRequest = { editName = false },
        title = { Text("Your name") },
        text = { OutlinedTextField(value = newName, onValueChange = { newName = it.take(60) }, singleLine = true) },
        confirmButton = {
            TextButton(onClick = {
                val n = newName.trim()
                if (n.length < 2) { toast(ctx, "Name must be at least 2 characters"); return@TextButton }
                editName = false
                scope.launch {
                    try { Repo.updateName(n); AppState.refreshMe(); toast(ctx, "Name updated ✅") }
                    catch (e: Exception) { toast(ctx, e.message ?: "Could not update") }
                }
            }) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = { editName = false }) { Text("Cancel") } }
    )
    if (confirmEditor) AlertDialog(
        onDismissRequest = { confirmEditor = false },
        title = { Text("Become an Editor?") },
        text = { Text("You will stay a Client too — switch anytime from Profile.") },
        confirmButton = {
            TextButton(onClick = {
                confirmEditor = false
                scope.launch {
                    try { Repo.becomeEditor(); AppState.refreshMe(); AppState.switchMode(false); nav.go("editorDetails") }
                    catch (e: Exception) { toast(ctx, e.message ?: "Could not update") }
                }
            }) { Text("Yes") }
        },
        dismissButton = { TextButton(onClick = { confirmEditor = false }) { Text("Cancel") } }
    )
}

private val FAQ = listOf(
    "How does payment work?" to "The client pays inside Sphere. The money stays in escrow until the editor delivers and the client approves. After approval, the editor gets paid.",
    "What is a verified editor?" to "The Sphere team checks every editor on a call and reviews their sample work. Approved editors get a code like SF-EDT-1234 and a ✔ badge.",
    "How do I choose an editor?" to "Post a job — verified editors in that category send bids. Compare profiles and prices, then select one. Or tap Hire on any editor profile.",
    "How do I send raw footage?" to "Add a Google Drive / WeTransfer link when posting the job.",
    "How do I become an editor?" to "Tap “Become an Editor” in Profile, fill in your details and sample link. Our team will call you to verify."
)

@Composable
fun SupportScreen(nav: NavHostController) {
    val ctx = LocalContext.current
    Page("Help & Support", onBack = { nav.popBackStack() }) {
        SupportCard()
        MenuRow("🚩", "Report a problem") { nav.go("report") }
        SectionTitle("Frequently asked questions")
        FAQ.forEach { (q, a) ->
            var open by remember { mutableStateOf(false) }
            CardBox(onClick = { open = !open }) {
                Text(q, fontWeight = FontWeight.Bold)
                if (open) Text(a, color = Muted, fontSize = 13.sp, modifier = Modifier.padding(top = 6.dp))
            }
        }
        SectionTitle("Policies")
        MenuRow("📄", "Terms & Conditions") { openUrl(ctx, Config.WEBSITE + "/terms.html") }
        MenuRow("🔒", "Privacy Policy") { openUrl(ctx, Config.WEBSITE + "/privacy.html") }
        MenuRow("💸", "Refund Policy") { openUrl(ctx, Config.WEBSITE + "/refund.html") }
        MenuRow("📍", "Contact Us") { openUrl(ctx, Config.WEBSITE + "/contact.html") }
    }
}

@Composable
fun ReportScreen(nav: NavHostController, jobId: String?) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val reasons = if (AppState.editorSide)
        listOf("Client is not releasing payment", "Client is not responding", "Client is asking for extra work", "Bad behaviour", "Something else")
    else listOf("Editor did not deliver", "Video quality is not good", "Editor is not responding", "Bad behaviour", "Something else")
    var reason by remember { mutableStateOf(reasons.first()) }
    var details by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    Page("Report a problem", onBack = { nav.popBackStack() }) {
        Dropdown("What is the problem?", reason, reasons) { reason = it }
        Field(details, { details = it.take(2000) }, "Describe the issue", "What happened, since when, and what you need…", minLines = 5)
        PrimaryButton(if (busy) "Sending…" else "Submit report", enabled = !busy) {
            if (details.trim().length < 10) { toast(ctx, "Please add a few more details"); return@PrimaryButton }
            scope.launch {
                busy = true
                try { Repo.report(jobId, reason, details.trim()); toast(ctx, "Report submitted ✅ The Sphere team will contact you soon."); nav.popBackStack() }
                catch (e: Exception) { toast(ctx, e.message ?: "Could not send the report") }
                busy = false
            }
        }
        MutedText("Urgent? Call ${Config.SUPPORT_PHONES.joinToString(" / ")}", 12)
    }
}

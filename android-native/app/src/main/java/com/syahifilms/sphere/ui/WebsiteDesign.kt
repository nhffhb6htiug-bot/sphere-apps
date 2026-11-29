package com.syahifilms.sphere.ui

import androidx.annotation.DrawableRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.navigation.NavHostController
import coil.ImageLoader
import coil.compose.AsyncImage
import coil.decode.SvgDecoder
import coil.request.ImageRequest
import com.syahifilms.sphere.R
import com.syahifilms.sphere.data.Profile
import com.syahifilms.sphere.data.Repo

// Visual-only native Compose counterparts to Sphere's original website design.
// Assets are bundled from /img in the same GitHub repo; no WebView and no external icon CDN.
object WebsiteColors {
    val Plum: Color get() = if (AppState.darkMode) Color(0xFFF4EEFA) else Color(0xFF18213E)
    val Violet: Color get() = if (AppState.darkMode) Color(0xFFC69AFF) else Color(0xFF7139E4)
    val Lilac: Color get() = if (AppState.darkMode) Color(0xFF30243B) else Color(0xFFF1E5FF)
    val Peach: Color get() = if (AppState.darkMode) Color(0xFF302330) else Color(0xFFFFE6D8)
    val Pink: Color get() = if (AppState.darkMode) Color(0xFF3A263B) else Color(0xFFF2E9FF)
    val Soft: Color get() = if (AppState.darkMode) Color(0xFF241A2B) else Color(0xFFFFF7FD)
    val Muted: Color get() = if (AppState.darkMode) Color(0xFFC4B7CE) else Color(0xFF606780)
    val Accent: Brush get() = Brush.horizontalGradient(if (AppState.darkMode) listOf(Color(0xFF70439B), Color(0xFFA43978)) else listOf(Color(0xFF7139E4), Color(0xFFA95BEA)))
    val Backdrop: Brush get() = Brush.verticalGradient(if (AppState.darkMode) listOf(Color(0xFF1B1221), Color(0xFF100C16), Color(0xFF1A1023)) else listOf(Color(0xFFF7D2F0), Color(0xFFFFE6D8), Color(0xFFE6DCFF), Color(0xFFEFD7F9)))
    val ClientBackdrop: Brush get() = if (AppState.darkMode) Backdrop else Brush.verticalGradient(listOf(Color(0xFFF9C5E5), Color(0xFFFFE2C8), Color(0xFFE6D7FF), Color(0xFFE4BAF6)))
    val Glass: Brush get() = Brush.linearGradient(if (AppState.darkMode) listOf(Color(0xFF2B2134), Color(0xFF201A29), Color(0xFF2B1B31)) else listOf(Color(0xF5FFFFFF), Color(0xF5FFF9FD), Color(0xF2F2E4FF)))
}

@Composable
fun GlassPanel(modifier: Modifier = Modifier, onClick: (() -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
    val shape = RoundedCornerShape(20.dp)
    val clickable = if (onClick != null) Modifier.clickable { onClick() } else Modifier
    Column(
        modifier
            .shadow(3.dp, shape, ambientColor = Color(0x151657FF))
            .clip(shape)
            .background(WebsiteColors.Glass)
            .border(1.dp, (if (AppState.darkMode) SphereBorder else Color(0xFFFDFCFF)), shape)
            .then(clickable)
            .padding(13.dp),
        content = content
    )
}

@Composable
fun WebsiteArt(@DrawableRes res: Int, label: String, modifier: Modifier = Modifier, scale: ContentScale = ContentScale.Fit) {
    Image(painter = painterResource(res), contentDescription = label, modifier = modifier, contentScale = scale)
}

@Composable
fun EditorWebsiteSvg(asset: String, label: String, modifier: Modifier = Modifier) {
    val ctx = LocalContext.current
    val loader = remember(ctx) { ImageLoader.Builder(ctx).components { add(SvgDecoder.Factory()) }.build() }
    val request = remember(ctx, asset) {
        ImageRequest.Builder(ctx).data("file:///android_asset/editor/" + asset + ".svg").build()
    }
    AsyncImage(model = request, contentDescription = label, imageLoader = loader, modifier = modifier, contentScale = ContentScale.Fit)
}

@Composable
fun WebsiteHomeHeader(nav: NavHostController, editor: Boolean = false) {
    val unread = load(AppState.me?.id) { Repo.unreadCount() }
    Row(Modifier.fillMaxWidth().padding(top = 8.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        if (editor) {
            WebsiteArt(R.drawable.sphere_header, "Sphere", Modifier.size(34.dp))
            Spacer(Modifier.width(7.dp))
            Text("Sphere", fontSize = 22.sp, fontWeight = FontWeight.ExtraBold, color = WebsiteColors.Plum)
            Spacer(Modifier.width(6.dp))
            Text("EDITOR", Modifier.clip(RoundedCornerShape(8.dp))
                .background(BlueSoft).padding(horizontal = 7.dp, vertical = 5.dp),
                fontSize = 9.sp, fontWeight = FontWeight.Bold, color = WebsiteColors.Violet)
        }
        if (editor) Spacer(Modifier.weight(1f))
        for ((emoji, dest) in listOf("🔔" to "notifications", "⚙️" to "settings")) {
            Box(Modifier.padding(end = 8.dp).size(if (editor) 42.dp else 50.dp)
                .clip(RoundedCornerShape(18.dp)).background(if (editor || AppState.darkMode) WebsiteColors.Glass else Brush.linearGradient(listOf(Color(0xFFDD9CFF), Color(0xFFAE54EE), Color(0xFF8B40DA))))
                .border(1.dp, SphereBorder, RoundedCornerShape(18.dp))
                .clickable { nav.go(dest) },
                contentAlignment = Alignment.Center) {
                BadgedBox(badge = { val n = unread.data ?: 0; if (dest == "notifications" && n > 0) Badge(containerColor = Color(0xFFEA497B)) { Text(n.toString(), color = Color.White) } }) { Text(emoji, fontSize = 23.sp) }
            }
        }
        if (!editor) {
            Spacer(Modifier.weight(1f))
            WebsiteArt(R.drawable.sphere_header, "Sphere", Modifier.size(43.dp))
            Spacer(Modifier.width(7.dp))
            Text("Sphere", fontSize = 25.sp, fontWeight = FontWeight.ExtraBold, color = WebsiteColors.Plum)
        }
    }
}

@Composable
fun WebsiteWelcome(me: Profile, subtitle: String = "Welcome to Sphere") {
    Row(Modifier.fillMaxWidth().padding(top = 3.dp, bottom = 12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Avatar(me.avatarUrl, me.name, 48.dp)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text("Hello, ${me.firstName} 👋", fontSize = 23.sp,
                fontWeight = FontWeight.ExtraBold, color = WebsiteColors.Plum, maxLines = 1)
            Text(subtitle, fontSize = 12.sp, color = WebsiteColors.Muted, maxLines = 2)
        }
    }
}

@Composable
fun WebsiteSectionTitle(text: String, onAll: (() -> Unit)? = null) {
    Row(Modifier.fillMaxWidth().padding(top=16.dp,bottom=12.dp),verticalAlignment=Alignment.CenterVertically){
        Text(text,Modifier.weight(1f),fontWeight=FontWeight.ExtraBold,fontSize=18.sp,color=WebsiteColors.Plum)
        if(onAll!=null) Text("See all ›",modifier=Modifier.clip(RoundedCornerShape(10.dp)).clickable { onAll() }.padding(6.dp),
            color=WebsiteColors.Violet,fontSize=13.sp,fontWeight=FontWeight.Bold)
    }
}

@Composable
fun WebsitePremium(onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.End){
        Row(Modifier.padding(vertical=6.dp).clip(RoundedCornerShape(28.dp))
            .background(WebsiteColors.Accent).clickable(onClick=onClick)
            .padding(horizontal=17.dp,vertical=9.dp),verticalAlignment=Alignment.CenterVertically){
            Text("💎",fontSize=22.sp)
            Spacer(Modifier.width(8.dp))
            Text("Get Premium",color=Color.White,fontSize=14.sp,fontWeight=FontWeight.ExtraBold)
        }
    }
}

@Composable
fun WebsiteExploreRow(onClick: (String)->Unit) {
    val shortcuts = listOf(
        Triple("Saved", R.drawable.explore_saved, "saved"),
        Triple("All Editors", R.drawable.explore_editors, "editors"),
        Triple("Sphere AI", R.drawable.explore_ai, "ai"),
        Triple("Verified PC", R.drawable.explore_pc, "verifiedPc"),
        Triple("Vault", R.drawable.explore_vault, "vault")
    )
    Row(Modifier.fillMaxWidth(), horizontalArrangement=Arrangement.spacedBy(4.dp)) {
        shortcuts.forEach { (label, art, route) ->
            Column(Modifier.weight(1f).clip(RoundedCornerShape(14.dp)).clickable { onClick(route) }
                .padding(vertical=4.dp),horizontalAlignment=Alignment.CenterHorizontally) {
                Box(Modifier.fillMaxWidth().aspectRatio(1f).padding(1.dp)
                    .clip(CircleShape).background(if (AppState.darkMode) SphereSurface else Color(0xEFFFFFFF))
                    .border(1.dp,SphereBorder,CircleShape).padding(3.dp),contentAlignment=Alignment.Center){
                    WebsiteArt(art,label,if (route == "verifiedPc") Modifier.fillMaxSize().padding(0.dp) else Modifier.fillMaxSize().padding(2.dp))
                }
                Spacer(Modifier.height(5.dp))
                Text(label,fontSize=10.sp,lineHeight=12.sp,fontWeight=FontWeight.Bold,
                    textAlign=TextAlign.Center,maxLines=2,color=WebsiteColors.Plum)
            }
        }
    }
}

@Composable
fun WebsiteToolGrid(onClick: (String)->Unit) {
    val tools=listOf(
        Triple("Verified\nPortfolios",R.drawable.tool_portfolios,"editors"),
        Triple("Project\nShowcase",R.drawable.tool_showcase,"jobs"),
        Triple("SafePay\nEscrow",R.drawable.tool_escrow,"escrow")
    )
    GlassPanel(Modifier.fillMaxWidth()) {
        WebsiteSectionTitle("Tools & Resources")
        Row(horizontalArrangement=Arrangement.spacedBy(10.dp)) {
            tools.forEach { (label,art,route) ->
                Column(Modifier.weight(1f).clip(RoundedCornerShape(20.dp)).clickable { onClick(route) },
                    horizontalAlignment=Alignment.CenterHorizontally){
                    Box(Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(20.dp))
                        .background(SphereSurface).padding(7.dp)){
                        WebsiteArt(art,label.replace("\n"," "),Modifier.fillMaxSize())
                    }
                    Text(label,textAlign=TextAlign.Center,fontSize=11.sp,lineHeight=14.sp,
                        fontWeight=FontWeight.SemiBold,color=WebsiteColors.Plum,modifier=Modifier.padding(top=7.dp,bottom=5.dp))
                }
            }
        }
    }
}

@Composable
fun WebsiteServiceGrid(onClick: (String)->Unit) {
    val tiles=listOf(
        Triple("Post a Job",R.drawable.service_post,"postJob"),
        Triple("Talent Search",R.drawable.service_talent,"editors"),
        Triple("My Projects",R.drawable.service_projects,"jobs"),
        Triple("Message",R.drawable.service_messages,"chats"),
        Triple("Payments",R.drawable.service_payments,"payments"),
        Triple("Profile",R.drawable.service_profile,"profile")
    )
    GlassPanel(Modifier.fillMaxWidth()) {
        WebsiteSectionTitle("Sphere Services")
        tiles.chunked(3).forEach { row ->
            Row(horizontalArrangement=Arrangement.spacedBy(9.dp),modifier=Modifier.padding(bottom=9.dp)) {
                row.forEach { (label,art,route) ->
                    WebsiteArt(
                        art,label,
                        Modifier.weight(1f).aspectRatio(1f)
                            .clip(RoundedCornerShape(19.dp)).clickable { onClick(route) },
                        ContentScale.Fit
                    )
                }
            }
        }
    }
}

@Composable
fun EditorShortcutGrid(nav: NavHostController) {
    WebsiteSectionTitle("Quick Actions",onAll={nav.go("jobs?tab=available")})
    val actions = listOf(
        listOf("Find Jobs","available-jobs","jobs?tab=available","Browse projects"),
        listOf("My Work","active-projects","jobs?tab=mine","Track projects"),
        listOf("Portfolio","portfolio","portfolio","Show your edits"),
        listOf("Earnings","earnings","earnings","View payouts")
    )
    Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(6.dp)){
        actions.forEach { (label,asset,route,subtitle) ->
            Column(Modifier.weight(1f).heightIn(min=119.dp).clip(RoundedCornerShape(23.dp))
                .background(WebsiteColors.Glass).border(1.5.dp,SphereBorder,RoundedCornerShape(23.dp))
                .clickable { nav.go(route) }.padding(horizontal=3.dp,vertical=7.dp),
                horizontalAlignment=Alignment.CenterHorizontally) {
                EditorWebsiteSvg(asset,label,Modifier.size(54.dp))
                Text(label,maxLines=2,overflow=TextOverflow.Ellipsis,textAlign=TextAlign.Center,
                    fontSize=11.sp,fontWeight=FontWeight.Bold,color=WebsiteColors.Plum)
                Text(subtitle,fontSize=9.sp,lineHeight=11.sp,textAlign=TextAlign.Center,color=WebsiteColors.Muted)
            }
        }
    }
}

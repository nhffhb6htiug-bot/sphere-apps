package com.syahifilms.sphere.ui

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.syahifilms.sphere.data.*
import org.json.JSONObject
import kotlinx.coroutines.launch

/** Server-controlled revision states; the client never decides fees or applies changes directly. */
@Composable
fun NativeRevisionPanel(job: Job, isClient: Boolean, isEditor: Boolean, stage: Repo.PreviewStage?, refreshProject: () -> Unit) {
    val ctx=LocalContext.current
    val scope=rememberCoroutineScope()
    val data=load(job.id,job.status,stage?.sent,stage?.approved) {
        Triple(
            Api.select("sp_revisions?job_id=eq.${job.id}&order=number.asc&select=*").mapObjects{it},
            Api.select("sp_change_requests?job_id=eq.${job.id}&order=created_at.asc&select=*").mapObjects{it},
            Api.select("sp_extra_payments?job_id=eq.${job.id}&select=*").mapObjects{it}
        )
    }
    var notes by remember(job.id){mutableStateOf("")}
    var busy by remember(job.id){mutableStateOf(false)}
    var confirm by remember(job.id){mutableStateOf<Pair<String,JSONObject>?>(null)}
    fun act(fn:String,args:JSONObject) {
        if(busy)return
        busy=true
        scope.launch {
            try { Api.rpc(fn,args); notes=""; data.reload(); refreshProject(); toast(ctx,"Updated — check project status") }
            catch(e:Exception){toast(ctx,e.message?:"Request not confirmed. Refresh before retrying.")}
            finally{busy=false}
        }
    }
    CardBox {
        Text("Revisions & changes",fontWeight=FontWeight.Bold)
        when {
            data.error!=null -> ErrorBox(data.error){data.reload()}
            data.data==null -> Loading()
            else -> {
                val (revs,changes,extras)=data.data
                KeyValue("Revisions used",revs.count{it.str("status")!="cancelled"}.toString())
                revs.forEach { r ->
                    Text("Revision #${r.str("number")} · ${r.str("status").replace('_',' ')}",fontWeight=FontWeight.SemiBold)
                    MutedText(r.str("notes"))
                    if(r.str("new_due_at").isNotBlank()) KeyValue("Next preview due",prettyDate(r.str("new_due_at")))
                    if(isClient && r.str("status")=="awaiting_payment") {
                        val extra=extras.firstOrNull{it.str("kind")=="revision" && it.str("ref_id")==r.str("id")}
                        if(extra!=null) KeyValue("Payment required","₹${extra.str("amount")}")
                        MutedText("Native checkout is disabled in this test build.")
                        TextButton(enabled=!busy,onClick={confirm="sp_rev_cancel" to JSONObject().put("p_rev",r.str("id"))}){Text("Cancel unpaid revision")}
                    }
                    Spacer(Modifier.height(8.dp))
                }
                if(isClient && job.status=="in-progress" && stage?.sent==true && !stage.approved && revs.none{it.str("status") in listOf("open","awaiting_payment")}) {
                    Field(notes,{notes=it.take(2000)},"What should change?","Describe the revision",minLines=3)
                    PrimaryButton("Request revision",enabled=!busy && notes.trim().length>=5){confirm="sp_rev_request" to JSONObject().put("p_job",job.id).put("p_notes",notes.trim())}
                    MutedText("The server determines whether this revision is free or requires payment.",11)
                }
                changes.forEach{ cr ->
                    Text("Change request · ${cr.str("status").replace('_',' ')}",fontWeight=FontWeight.Bold)
                    MutedText(cr.str("details"))
                    KeyValue("Extra price","₹${cr.str("extra_price")}")
                    KeyValue("Extra hours",cr.str("extra_hours"))
                    if(isEditor && cr.str("status")=="pending") Row {
                        TextButton(enabled=!busy,onClick={confirm="sp_cr_answer" to JSONObject().put("p_cr",cr.str("id")).put("p_accept",true).put("p_note",JSONObject.NULL)}){Text("Accept")}
                        TextButton(enabled=!busy,onClick={confirm="sp_cr_answer" to JSONObject().put("p_cr",cr.str("id")).put("p_accept",false).put("p_note",JSONObject.NULL)}){Text("Reject")}
                    }
                    if(isClient && cr.str("status") in listOf("pending","accepted_awaiting_payment")) TextButton(enabled=!busy,onClick={confirm="sp_cr_cancel" to JSONObject().put("p_cr",cr.str("id"))}){Text("Cancel request")}
                }
                if(isClient && job.status=="in-progress" && changes.none{it.str("status") in listOf("pending","accepted_awaiting_payment")}) {
                    var details by remember(job.id){mutableStateOf("")}
                    var price by remember(job.id){mutableStateOf("")}
                    var hours by remember(job.id){mutableStateOf("")}
                    var link by remember(job.id){mutableStateOf("")}
                    Text("Request additional changes",fontWeight=FontWeight.Bold)
                    Field(details,{details=it.take(2000)},"Details",minLines=3)
                    Field(price,{price=it.filter{c->c.isDigit()}.take(7)},"Extra price (₹)")
                    Field(hours,{hours=it.filter{c->c.isDigit()}.take(3)},"Extra hours")
                    Field(link,{link=it.take(500)},"Reference HTTPS link (optional)")
                    val amount=price.toIntOrNull()?:0
                    val extraHours=hours.toIntOrNull()?:0
                    PrimaryButton("Send change request",enabled=!busy && details.trim().length>=10 && amount in 0..1000000 && (link.isBlank()||validProjectReferenceLinks(link))){
                        confirm="sp_cr_create" to JSONObject().put("p_job",job.id).put("p_details",details.trim()).put("p_extra_price",amount).put("p_extra_hours",extraHours).put("p_link",link.ifBlank{null}?:JSONObject.NULL).put("p_file_ids",org.json.JSONArray())
                    }
                }
            }
        }
    }
    confirm?.let{ (fn,args) -> AlertDialog(onDismissRequest={confirm=null},title={Text("Confirm project change")},text={Text("Sphere will validate this request on the server. Review the details before confirming.")},confirmButton={TextButton(onClick={confirm=null;act(fn,args)}){Text("Confirm")}},dismissButton={TextButton(onClick={confirm=null}){Text("Cancel")}}) }
}

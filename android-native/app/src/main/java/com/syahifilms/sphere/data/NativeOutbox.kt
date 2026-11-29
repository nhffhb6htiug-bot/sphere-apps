package com.syahifilms.sphere.data

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Text only; encrypted per account and conversation. Never automatically retry permanent denials. */
data class PendingText(val id: String, val text: String, val failed: Boolean = false)

object NativeOutbox {
    private fun key(user: String, other: String) = "outbox_v1_${user}_$other"
    fun read(user: String, other: String): List<PendingText> {
        if (Api.userId != user) return emptyList()
        val raw = Api.getPref(key(user, other)) ?: return emptyList()
        return JSONArray(SessionCipher.decrypt(raw)).mapObjects { PendingText(it.str("id"), it.str("text"), it.optBoolean("failed")) }
    }
    fun write(user: String, other: String, rows: List<PendingText>) {
        require(Api.userId == user)
        require(rows.size <= 100)
        if(rows.isEmpty()) Api.setPref(key(user, other), null)
        else {
            val json = JSONArray()
            rows.forEach { json.put(JSONObject().put("id", it.id).put("text", it.text).put("failed", it.failed)) }
            Api.setPref(key(user, other), SessionCipher.encrypt(json.toString()))
        }
    }
    fun newMessage(text: String) = PendingText(UUID.randomUUID().toString(), text)
}

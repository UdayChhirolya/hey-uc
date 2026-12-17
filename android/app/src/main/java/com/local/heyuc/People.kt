package com.local.heyuc

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.provider.ContactsContract

/** Finds a contact from how the user says the name ("Rahul" → "Rahul 2", "mummy" → "Maa ❤️" if taught). */
object People {
    class Person(val name: String, val number: String)

    fun find(context: Context, spoken: String, memory: List<String>): Person? {
        if (context.checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) return null
        val digits = spoken.filter { it.isDigit() }
        if (digits.length >= 10) return Person(spoken, digits)
        // Taught aliases: 'WhatsApp: "Mummy" = the chat named "Maa ❤️"'
        var want = spoken.trim()
        for (fact in memory) {
            val m = Regex("\"([^\"]+)\"[^\"]*=[^\"]*\"([^\"]+)\"").find(fact) ?: continue
            if (m.groupValues[1].equals(want, true)) { want = m.groupValues[2]; break }
        }
        val all = mutableListOf<Person>()
        context.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            arrayOf(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME, ContactsContract.CommonDataKinds.Phone.NUMBER),
            null, null, null
        )?.use { c ->
            while (c.moveToNext()) {
                val n = c.getString(0) ?: continue
                val num = c.getString(1) ?: continue
                all.add(Person(n, num))
            }
        }
        val w = norm(want)
        if (w.isEmpty()) return null
        return all.map { it to score(norm(it.name), w) }.filter { it.second >= 60 }.maxByOrNull { it.second }?.first
    }

    private fun norm(s: String) = s.lowercase().replace(Regex("[^\\p{L}\\p{N} ]"), " ").replace(Regex("\\s+"), " ").trim()

    private fun score(name: String, want: String): Int {
        if (name == want) return 100
        val bare = name.replace(Regex("[0-9]"), "").trim()
        if (bare == want) return 95
        if (sound(bare) == sound(want)) return 88
        val first = name.split(" ").first()
        if (first == want || sound(first) == sound(want)) return 70
        if (name.startsWith(want)) return 65
        if (want.length >= 4 && name.contains(want)) return 60
        return 0
    }

    /** Rough "sounds alike" key for Indian names: dheeraj = diraj = dhiraj. */
    private fun sound(s: String): String = s.lowercase()
        .replace("ee", "i").replace("oo", "u").replace("aa", "a")
        .replace("dh", "d").replace("th", "t").replace("bh", "b").replace("kh", "k").replace("gh", "g").replace("ph", "f").replace("sh", "s")
        .replace("w", "v").replace("z", "j").replace("y", "i")
        .replace(Regex("[^a-z0-9]"), "")
        .replace(Regex("(.)\\1+"), "$1")
}

package vn.c4studio.ndiscreen

import java.io.ByteArrayOutputStream

/** Giá trị AMF0 tối thiểu cho lệnh/metadata RTMP */
sealed class Amf {
    data class Num(val v: Double) : Amf()
    data class Bool(val v: Boolean) : Amf()
    data class Str(val v: String) : Amf()
    data class Obj(val props: List<Pair<String, Amf>>) : Amf()
    data class Ecma(val props: List<Pair<String, Amf>>) : Amf()
    object Null : Amf()
    object Undefined : Amf()

    fun prop(key: String): Amf? = when (this) {
        is Obj -> props.firstOrNull { it.first == key }?.second
        is Ecma -> props.firstOrNull { it.first == key }?.second
        else -> null
    }
    val str: String? get() = (this as? Str)?.v
    val num: Double? get() = (this as? Num)?.v
}

object Amf0 {
    fun encode(vararg values: Amf): ByteArray {
        val out = ByteArrayOutputStream()
        values.forEach { write(it, out) }
        return out.toByteArray()
    }

    private fun u16(out: ByteArrayOutputStream, v: Int) { out.write((v shr 8) and 0xFF); out.write(v and 0xFF) }
    private fun u32(out: ByteArrayOutputStream, v: Int) { out.write((v ushr 24) and 0xFF); out.write((v shr 16) and 0xFF); out.write((v shr 8) and 0xFF); out.write(v and 0xFF) }
    private fun key(out: ByteArrayOutputStream, k: String) { val b = k.toByteArray(Charsets.UTF_8); u16(out, b.size); out.write(b) }

    private fun write(v: Amf, out: ByteArrayOutputStream) {
        when (v) {
            is Amf.Num -> { out.write(0x00); val bits = java.lang.Double.doubleToLongBits(v.v); for (i in 7 downTo 0) out.write(((bits ushr (i * 8)) and 0xFF).toInt()) }
            is Amf.Bool -> { out.write(0x01); out.write(if (v.v) 1 else 0) }
            is Amf.Str -> { val b = v.v.toByteArray(Charsets.UTF_8); out.write(0x02); u16(out, b.size); out.write(b) }
            is Amf.Obj -> { out.write(0x03); v.props.forEach { (k, x) -> key(out, k); write(x, out) }; out.write(0); out.write(0); out.write(9) }
            is Amf.Ecma -> { out.write(0x08); u32(out, v.props.size); v.props.forEach { (k, x) -> key(out, k); write(x, out) }; out.write(0); out.write(0); out.write(9) }
            Amf.Null -> out.write(0x05)
            Amf.Undefined -> out.write(0x06)
        }
    }

    fun decodeAll(d: ByteArray): List<Amf> {
        val r = Reader(d)
        val out = ArrayList<Amf>()
        while (true) { out.add(r.next() ?: break) }
        return out
    }

    private class Reader(val d: ByteArray) {
        var i = 0
        fun u16(): Int? { if (i + 2 > d.size) return null; val v = ((d[i].toInt() and 0xFF) shl 8) or (d[i + 1].toInt() and 0xFF); i += 2; return v }
        fun u32(): Int? { if (i + 4 > d.size) return null; var v = 0; repeat(4) { v = (v shl 8) or (d[i + it].toInt() and 0xFF) }; i += 4; return v }
        fun str(n: Int): String? { if (n < 0 || i + n > d.size) return null; val s = String(d, i, n, Charsets.UTF_8); i += n; return s }
        fun props(): List<Pair<String, Amf>>? {
            val out = ArrayList<Pair<String, Amf>>()
            while (true) {
                if (i + 3 > d.size) return out
                if (d[i].toInt() == 0 && d[i + 1].toInt() == 0 && d[i + 2].toInt() == 9) { i += 3; return out }
                val kl = u16() ?: return null
                val k = str(kl) ?: return null
                val v = next() ?: return null
                out.add(k to v)
            }
        }
        fun next(): Amf? {
            if (i >= d.size) return null
            val t = d[i].toInt() and 0xFF; i++
            return when (t) {
                0x00 -> { if (i + 8 > d.size) return null; var bits = 0L; repeat(8) { bits = (bits shl 8) or (d[i + it].toLong() and 0xFF) }; i += 8; Amf.Num(java.lang.Double.longBitsToDouble(bits)) }
                0x01 -> { if (i >= d.size) return null; val b = d[i].toInt() != 0; i++; Amf.Bool(b) }
                0x02 -> { val l = u16() ?: return null; Amf.Str(str(l) ?: return null) }
                0x0C -> { val l = u32() ?: return null; Amf.Str(str(l) ?: return null) }
                0x03 -> Amf.Obj(props() ?: return null)
                0x08 -> { u32() ?: return null; Amf.Ecma(props() ?: return null) }
                0x0A -> { val n = u32() ?: return null; repeat(n) { next() ?: return null }; Amf.Undefined }
                0x05 -> Amf.Null
                0x06 -> Amf.Undefined
                else -> null
            }
        }
    }
}

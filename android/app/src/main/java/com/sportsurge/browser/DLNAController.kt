package com.sportsurge.browser

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.URL

data class DLNADevice(
    val usn: String,
    val friendlyName: String,
    val controlUrl: String,
    val serviceType: String
)

object DLNAController {
    suspend fun discover(): List<DLNADevice> = withContext(Dispatchers.IO) {
        val locations = mutableMapOf<String, String>()
        try {
            val socket = DatagramSocket().apply { soTimeout = 2000 }
            val group = InetAddress.getByName("239.255.255.250")
            val targets = listOf(
                "urn:schemas-upnp-org:device:MediaRenderer:1",
                "urn:schemas-upnp-org:service:AVTransport:1"
            )
            for (st in targets) {
                val msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: $st\r\n\r\n"
                val bytes = msg.toByteArray()
                socket.send(DatagramPacket(bytes, bytes.size, group, 1900))
            }
            val buf = ByteArray(4096)
            val deadline = System.currentTimeMillis() + 2200L
            while (System.currentTimeMillis() < deadline) {
                try {
                    val pkt = DatagramPacket(buf, buf.size)
                    socket.receive(pkt)
                    val raw = String(pkt.data, 0, pkt.length)
                    var loc: String? = null
                    var usn: String? = null
                    raw.split("\r\n").forEach { line ->
                        val idx = line.indexOf(':')
                        if (idx > 0) {
                            val k = line.substring(0, idx).trim().uppercase()
                            val v = line.substring(idx + 1).trim()
                            if (k == "LOCATION") loc = v
                            else if (k == "USN") usn = v
                        }
                    }
                    if (loc != null) locations[usn ?: loc!!] = loc!!
                } catch (_: Exception) {
                    break
                }
            }
            socket.close()
        } catch (_: Exception) {}

        locations.mapNotNull { (usn, loc) -> fetchDescription(usn, loc) }
    }

    private fun fetchDescription(usn: String, location: String): DLNADevice? {
        return try {
            val conn = URL(location).openConnection() as HttpURLConnection
            conn.connectTimeout = 3000
            conn.readTimeout = 3000
            val xml = conn.inputStream.bufferedReader().use { it.readText() }
            val name = Regex("<friendlyName>(.*?)</friendlyName>", RegexOption.DOT_MATCHES_ALL)
                .find(xml)?.groupValues?.get(1)?.trim() ?: URL(location).host
            val svc = Regex("<service>.*?AVTransport.*?</service>", RegexOption.DOT_MATCHES_ALL)
                .find(xml)?.value ?: return null
            val ctrlPath = Regex("<controlURL>(.*?)</controlURL>", RegexOption.DOT_MATCHES_ALL)
                .find(svc)?.groupValues?.get(1)?.trim() ?: return null
            val svcType = Regex("<serviceType>(.*?)</serviceType>", RegexOption.DOT_MATCHES_ALL)
                .find(svc)?.groupValues?.get(1)?.trim() ?: return null
            val ctrlUrl = URL(URL(location), ctrlPath).toString()
            DLNADevice(usn, name, ctrlUrl, svcType)
        } catch (_: Exception) {
            null
        }
    }

    suspend fun cast(device: DLNADevice, streamUrl: String, title: String): Result<Unit> = withContext(Dispatchers.IO) {
        runCatching {
            val escUrl = xmlEscape(streamUrl)
            val escTitle = xmlEscape(title)
            val didl = """
                <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
                  <item id="0" parentID="-1" restricted="1">
                    <dc:title>$escTitle</dc:title>
                    <upnp:class>object.item.videoItem</upnp:class>
                    <res protocolInfo="http-get:*:application/x-mpegurl:*">$escUrl</res>
                  </item>
                </DIDL-Lite>
            """.trimIndent()
            sendSoap(device, "SetAVTransportURI", "<InstanceID>0</InstanceID><CurrentURI>$escUrl</CurrentURI><CurrentURIMetaData>${xmlEscape(didl)}</CurrentURIMetaData>")
            sendSoap(device, "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>")
        }
    }

    private fun sendSoap(device: DLNADevice, action: String, body: String) {
        val envelope = """
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
              <s:Body>
                <u:$action xmlns:u="${device.serviceType}">$body</u:$action>
              </s:Body>
            </s:Envelope>
        """.trimIndent()
        val conn = URL(device.controlUrl).openConnection() as HttpURLConnection
        conn.requestMethod = "POST"
        conn.doOutput = true
        conn.setRequestProperty("Content-Type", "text/xml; charset=\"utf-8\"")
        conn.setRequestProperty("SOAPAction", "\"${device.serviceType}#$action\"")
        conn.outputStream.use { it.write(envelope.toByteArray()) }
        val code = conn.responseCode
        if (code !in 200..299) error("DLNA HTTP $code")
    }

    private fun xmlEscape(s: String) = s
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace("\"", "&quot;")
}

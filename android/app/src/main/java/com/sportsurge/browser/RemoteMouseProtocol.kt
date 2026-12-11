package com.sportsurge.browser

/**
 * Line-based TCP protocol between the phone touchpad (client) and the TV cursor service (server).
 *
 * Handshake (client -> server):
 *   HELLO <clientId> <token|-> <deviceName...>
 * Server replies:
 *   OK                 token accepted, client may send commands
 *   PIN                a 4-digit PIN is now shown on the TV; client must send "PIN <code>"
 *   OK <token>         (reply to PIN) paired; client stores the token for next time
 *   BAD                wrong PIN
 *
 * Commands (client -> server, after OK):
 *   M <dx> <dy>        move cursor by TV pixels
 *   S <dx> <dy>        scroll (swipe) by TV pixels, same direction as the fingers moved
 *   C                  tap at the cursor
 *   LC                 long-press at the cursor
 *   BACK | HOME | RECENTS
 *   REFRESH            reload the page (Sportsurge app) or send the refresh key to other apps
 *   T <base64 utf-8>   append text to the focused input field
 *   OPEN <base64 url>  open the page in the TV's Sportsurge browser (Send to TV)
 *   BKSP               delete last character of the focused input field
 *   ENTER              IME "go"/enter on the focused input field
 *   PING               keep-alive (server replies PONG)
 */
object RemoteMouseProtocol {
    const val PORT = 47800
    const val SERVICE_TYPE = "_ssmouse._tcp."
}

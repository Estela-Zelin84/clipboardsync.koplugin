local _ = require("gettext")
return {
    fullname = _("Clipboard sync"),
    description = _([[Sync clipboard text between this device and your phone via ntfy.sh.

No companion server required — both devices act as clients to the
free ntfy.sh relay service. Works over any network.

Bidirectional:
- Push selected text or clipboard to your phone
- Pull your phone's clipboard into KOReader

See plugin help for setup instructions.]]),
}

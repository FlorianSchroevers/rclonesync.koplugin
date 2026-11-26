local _ = require("gettext")
return {
    fullname = _("rclone sync"),
    version = "1.0.0",
    description = _([[Keeps a local folder in step with any rclone remote (WebDAV, Nextcloud, S3, Google Drive, …). Runs in the background when Wi-Fi connects. Can copy only, or mirror including deletions. KOReader's .sdr metadata folders are excluded by default.]]),
}

# Data handling

Dumptruck processes the folders you select on your Mac. Its reports, receipts,
and MHL records can contain file names, paths, timestamps, machine and user
identifiers, and media thumbnails or metadata. Destination copies and exported
reports may disclose these details to anyone who receives them. Local job
history and settings also retain information about jobs and selected paths.

When automatic checks are on, Dumptruck asks GitHub for the list of releases
at most once a day. You can also check from the Dumptruck menu. GitHub sees
your connection's IP address. Dumptruck sets the User-Agent header to its
name and version. The request includes no user name, job, drive or file
details. You choose when to download an update. Turn off automatic checks
in Settings > Display.

Choosing Download Update requests the installer from GitHub. GitHub sees
your connection and the release you request. Private downloads use the
signed-in GitHub CLI on this Mac and require access to the private release.
You can choose a private disk image already on your Mac instead. Dumptruck
checks downloaded files against the release checksum and asks macOS to
verify the disk image and app before installation. No footage, job history
or drive list goes into the update request. Installation requires a separate
click on Install and Relaunch.

Remote webhook notifications are optional. When enabled, the app sends the
configured HTTPS endpoint a job ID, job label, verdict, phase, verification
flags, timestamps, and aggregate counts. The job label may contain client or
production information. The receiving service also sees the connection's IP
address. Media files, file lists, and source or destination paths are not
fields in the webhook payload.

The app stores webhook bearer credentials in the macOS Keychain. The recipient
controls retention and access to received notifications. Use an endpoint you
are authorized to share job information with. Remove confidential information
before attaching reports, logs, or screenshots to a public issue.

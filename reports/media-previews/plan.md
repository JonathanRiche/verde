# Media previews in chats: findings and plan

## How it works today
| | User image attachment | User file attachment (PDF, MP4…) | Agent file path (`/abs/x.png`, relative, md link, codex citation) |
|---|---|---|---|
| Android / iOS | Thumbnail (max 160), tap = full view + share | Name/size chip, not openable (host refuses non-image reads) | Tappable text link -> in-app file viewer. MP4 falls into the text viewer, so it only offers a download |
| Web | Thumbnail, not clickable | Label | Markdown links to known extensions open the viewer. Backticked paths and MP4 are not links |
| Desktop | Thumbnail (GPU texture) | Label | Link -> viewer tab; MP4 opens in the system player |

File bytes: `GET /api/file` on the host's gateway (bearer/session, `repository:read`, only registered
workspace/repo roots). It already streams with **no size cap** and supports single **Range** requests,
`If-Range`, `Last-Modified`, and `video/mp4`. Client caps: 32 MB for in-memory previews; none for downloads.
Mobile already has authenticated, TLS-pinned range readers for audio on both platforms.
Images attached by the user go through `chat.attachment.read` (16 MB, images only).

## Decision
No host protocol change and no mobile core change. No heavy dependency: Android adds `media3-exoplayer` + `media3-ui`
(AndroidX; needed for buffering over a remote link and standard controls). iOS uses AVKit, web uses `<video>`.
Desktop has no video decoder: poster tile + system player.

## Shared behaviour (all platforms must match)
- Types: images `png jpg jpeg webp gif bmp`; videos `mp4 m4v mov` (web also `webm`). No SVG preview.
- Source: file citations in *settled* (not streaming) agent/user markdown, both links and backticked paths.
  Not from fenced code blocks. Distinct paths, in order, first 12 per message.
- Placement: one horizontally scrolling strip under the message text. The inline link stays exactly as it is.
- Tile: media height 160 (max width 240, aspect fit, radius 8) inside today's attachment tile style
  (PanelAlt surface, radius 10, padding 6), file name below in the label style. Placeholder keeps the same height.
- Video tile: poster, centred play button, duration bottom right (`m:ss`). Never autoplays.
- Tap: opens the existing file viewer (image: existing full view; video: player with standard controls).
  Existing Download/Share/open actions stay in the viewer header.
- Failure (missing, forbidden, too large, undecodable, offline host): image tile disappears and only the inline link remains.
  A video whose poster can't be read but which exists keeps a plain dark tile with the play button.
- Fetch: only via the existing `/api/file` path and host resolution used when tapping the link. When the path exists on
  several hosts, preview (and open) the origin host's copy. Never connect to a host that isn't already connected.
- Lazy: only when the tile is composed/visible. At most 2 preview fetches at once per host.
- Limits: images up to 16 MB (4 MB on metered data; above that a tap-to-load tile). Video poster reads at most 4 MB of ranges
  (1 MB metered); beyond it, plain tile. The video itself streams only after the user taps.
- Cache: in-memory decoded thumbnails, LRU 24 MB, plus remembered misses; nothing written to disk.
- Accessibility: tile is one button named "Image <name>" / "Play video <name>[, duration]", keyboard focusable.

## Effort
| | Size | Work |
|---|---|---|
| Android | ~500 lines | strip, loader, Media3 player over the pinned range reader |
| iOS | ~500 lines | same over AVPlayer / AVAssetImageGenerator |
| Web | ~200 lines | strip, `<video>`, CSP `media-src`, backticked media links |
| Desktop | ~400 lines | strip in the transcript, poster via `ffmpeg`/`qlmanage` when present, else plain tile |

Release CI recently took 14-19 min (Android) and 21-25 min (iOS).

## Not covered
MP4s *attached by the user* stay a chip: hosts refuse to serve non-image attachments today, so clients cannot open them
at all. That needs a new daemon read route and a host update; proposed as a follow-up.

## Clarifications
- Tapping a video *tile* opens the viewer and starts playing (that tap is the play tap). Opening the same file from a link or the
  Files tab shows the player paused.
- No strip in collapsed/expanded "Thought" rows, tool rows or while streaming.
- The media box is always 160 tall; its width is `160 * aspect` clamped to 96–240, image fitted and centred on the muted fill.
- Mobile cache key includes a hash of the message text, so a file overwritten later (`shot.png`) shows fresh in the new message.
  Remembered misses expire after 60 s; retryable failures (offline, busy, timeout) are not remembered.
- Honour EXIF orientation in thumbnails. The poster is the frame at time 0.

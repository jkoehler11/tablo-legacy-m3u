# tablo-legacy-m3u

Turn a first-generation, network-connected **Nuvyyo Tablo** into a plain M3U
live TV source with an XMLTV guide, so Jellyfin, Emby, Dispatcharr, or anything
else that understands IPTV can watch it.

Tablo never shipped an M3U or HDHomeRun interface, and the vendor's own apps for
these devices were shut down in September 2026. The local REST API on port 8885,
however, is still open and still works. This project wraps it.

## Which hardware this works with

This speaks the **legacy local REST API on port 8885**. Whether a unit has it is a
one-command question — if this returns JSON with a `model` field, the unit is
supported:

```sh
curl -s http://<tablo-ip>:8885/server/info
```

| Hardware | Works | Notes |
| --- | --- | --- |
| Legacy network Tablo — 2-Tuner, 4-Tuner, DUAL LITE, QUAD (Nuvyyo era, firmware 2.2.x) | **Yes** | What this project was written against: a Tablo 2-Tuner on firmware 2.2.60. No authentication anywhere — every endpoint answers unauthenticated. Set `MAX_SESSIONS` to the number of tuners the unit actually has (default 2). |
| 4th-generation Tablo (2023 and later, the current models) | **No** | There is no local API at all. It is managed through Tablo's cloud service and the only API is cloud-authenticated, so there is no port to point a bridge at. This is a different device, not a different firmware. |
| Legacy HDMI-only models (Tablo DUAL HDMI, QUAD HDMI) | **No** (expected) | Different firmware branch; they stream to a TV over HDMI rather than over the network. Run the command above before assuming. |
| HDHomeRun and other network tuners | Not applicable | They already speak M3U/HDHomeRun or are supported natively by Jellyfin, Emby and Dispatcharr — no bridge needed. |

```
antenna ──► Tablo (2 or 4 tuners)
                │  POST /guide/channels/<id>/watch  ──► HLS
                ▼
        tablo-bridge  (:8050)          tablo-epg
        /playlist.m3u                  filtered /guide.xml
        /stream/<id>.ts  ◄── ffmpeg remux of the HLS
                │
                ▼
        Jellyfin / Emby / Dispatcharr
```

## What it does

- `tablo-bridge` — serves `/playlist.m3u`, one entry per channel the Tablo has
  tuned, rebuilt live from the device on every request. `/stream/<id>.ts` opens
  a Tablo watch session and remuxes its HLS to continuous MPEG-TS with ffmpeg
  stream copy, so any M3U client can play it. Returns `503` when no tuner is
  free.
- `tablo-epg` — downloads a big public XMLTV feed on a timer, keeps only the
  stations you list, and rewrites `/data/guide.xml` atomically. The Tablo's own
  guide data is gone (the cloud service behind it was retired), so this is how
  the channels get listings.

## Quick start

```sh
git clone <this repo> && cd tablo-legacy-m3u
cp .env.example .env                     # set TABLO_HOST and PUBLIC_HOST
cp channels.example.json data/channels.json   # set your stations
docker compose up -d --build             # ffmpeg apt install makes this slow once
```

### Prebuilt image

Every push to `master` publishes the image to GitHub Container Registry, so you
can skip the local build (`linux/amd64`):

```sh
docker pull ghcr.io/jkoehler11/tablo-legacy-m3u:latest
```

To run the published image instead of building, drop `build: .` from both
services in `compose.yaml` and add:

```yaml
services:
  tablo-bridge:
    image: ghcr.io/jkoehler11/tablo-legacy-m3u:latest
  tablo-epg:
    image: ghcr.io/jkoehler11/tablo-legacy-m3u:latest
```

Tags: `latest` (default branch), `sha-<commit>` for every build, and `<version>`
/ `<major>.<minor>` for `v*` tags. CI builds and smoke-tests every pull request
(`scripts/smoke-test.sh`: every module in `/app` must import, and the bridge must
boot and answer HTTP), so an image that cannot start never reaches the registry.

Then point a client at it:

- Playlist: `http://<PUBLIC_HOST>/playlist.m3u`
- Guide: `http://<PUBLIC_HOST>/guide.xml`

In Jellyfin: **Dashboard → Live TV → Tuner Devices → M3U Tuner** with the
playlist URL, then **TV Guide Data Providers → XMLTV** with the guide URL.
Channel numbers and `tvg-id`s already match, so no manual mapping is needed.

## Configuration

| Variable | Where | Meaning |
| --- | --- | --- |
| `TABLO_HOST` | bridge | Tablo address on the LAN (API is port 8885) |
| `PUBLIC_HOST` | bridge | `host:port` clients use to reach the bridge |
| `PORT` | bridge | listen port, default `8050` |
| `GROUP_NAME` | bridge | M3U `group-title`, default `Live TV` |
| `GUIDE_XML` | bridge | file served at `/guide.xml`, default `/data/guide.xml` |
| `FFMPEG` | bridge | ffmpeg binary, default `ffmpeg` |
| `PROBESIZE` | bridge | bytes ffmpeg may read before it settles the stream list, default `1000000` |
| `ANALYZEDURATION` | bridge | cap on that probe in microseconds, default `3000000` (3 s) |
| `PROBE_TRIES` | bridge | retunes the session if the probe sees video but no audio, default `2` |
| `PROBE_INFO_TIMEOUT` | bridge | seconds to wait for ffmpeg's stream list, default `8` |
| `EPG_CONFIG` | epg | channel map, default `/data/channels.json` |
| `EPG_OUT` | epg | output guide, default `/data/guide.xml` |
| `EPG_INTERVAL` | epg | refresh seconds, default `21600` (6h) |
| `EPG_RETRY` | epg | seconds before retrying a failed fetch, default `1800` (30 min) |
| `DEBUG` | bridge | `1` logs tune timings |

### channels.json

```json
{
  "sources": [
    "https://epgshare01.online/epgshare01/epg_ripper_US_LOCALS1.xml.gz",
    "https://vcicio.github.io/US-EPG/states/MN.xml.gz"
  ],
  "channels": {
    "WCCO-DT.us_locals1": {"id": "WCCO", "name": "4.1 WCCO"}
  }
}
```

`id` is the guide channel id. A client matches it to the playlist `tvg-id`
(the channel number the Tablo reports) first and falls back to a display-name,
so either the number (`"4.1"`) or the station call sign (`"WCCO"`) maps. This
deployment uses call signs because Dispatcharr's EPG channel mapping is built
on them; `name` becomes the first display-name and always matches.

`sources` is tried in order and the results are merged; the first feed that has
listings for every mapped channel ends the round, so a fallback only costs a
request when the primary is incomplete. That matters because a public feed
occasionally republishes mid-write: the `.gz` passes `gzip -t`, but the XML
inside stops mid-element, whole channel ranges go missing, and the guide
silently expires while every download still looks successful. A truncated feed
contributes whatever it parsed before the break, `guide.xml` is replaced only
when every mapped channel has at least one programme (so a bad download keeps
the last good guide), and failures retry after `EPG_RETRY` instead of waiting
the full `EPG_INTERVAL`. A single `"source"` string from older configs still
works.

Finding the source ids: download the feed once and grep for your call sign —

```sh
curl -sL "$SOURCE" | zcat | grep -oE '<channel id="[^"]*(WCCO|KSTP)[^"]*"'
```

## Using it behind Dispatcharr

Dispatcharr can consume the bridge the same way a client does: add the playlist
as an M3U account, add `guide.xml` as an XMLTV source, create channels from the
imported streams, and put them in a channel profile so it only serves the ones
you want.

One caveat, learned the hard way: **Dispatcharr's stream proxy gives up on an
upstream after about three seconds, and a Tablo can take nine seconds to hand
out a tuner when a stale session is holding one.** Through the proxy that
produces a `188`-byte "Channel is stopping" frame instead of video. Until the
bridge grows a warm-session cache, point the media server's *tuner* straight at
the bridge and let Dispatcharr serve only the guide.

## Known limitations

- **Tuner sessions leak.** The device has no release endpoint (`DELETE` returns
  404). A session lingers after the client disconnects and is only reclaimed
  when another request needs the tuner — which is where the multi-second
  `watch` stalls come from. With two tuners, overlapping viewers can queue.
- **No keepalive is required in practice** — polling the HLS playlist keeps the
  session alive — but sessions are not explicitly closed.
- **MPEG-TS only.** The bridge stream-copies, so no transcoding. If a client
  cannot play H.264/AAC in TS, the media server has to transcode.
- **HEAD is refused on purpose** (405). Some probes treat a 200-with-no-body as
  a dead channel.
- Everything is OTA-only; there is no IPTV or OTT content on these devices.

## Notes on the device API

See [docs/TABLO-API.md](docs/TABLO-API.md) for the endpoints, the HLS play
structure, byte-range segments, token rotation, and tuner behaviour.

## Credits

Prior art that informed this: `macoirc/tablo_npvr` (M3U generator, redirects to
the Tablo playlist), `tmm1/tablo-for-channels` (Go, Channels DVR), and Nuvyyo's
own Kodi add-on. Guide data comes from whatever XMLTV feed you point it at;
the example uses epgshare01.

## Licence

MIT. Unaffiliated with Nuvyyo/Tablo. This talks to an undocumented API on
end-of-life hardware; it can break whenever the device firmware changes, and
the vendor has already stopped supporting these models.
## Closed captions

The Tablo carries CEA-608/708 inside the H.264 SEI, which no player can select as a
track, and a transport stream has no text subtitle type — so the bridge converts the
captions to **DVB subtitles (bitmap)** and muxes them into the same TS:

- `/stream/<oid>.ts` relays `h264 + aac + dvb_subtitle`. Video is still `-c copy`;
  `?cc=0` asks for the bare relay without the subtitle PID.
- `dvbcc.py` renders each cue to a 2-bit bitmap with an alpha threshold and encodes
  EN 300 743 display sets (display definition, page/region composition, CLUT, object
  data with the interlaced field split and 2-bit RLE).
- `TSInjector` reads the PAT, rewrites the PMT once to append PID `0x1A0`
  (stream type `0x06` + subtitling descriptor), tracks `(video PTS, wallclock)` from
  each video PES start, and splices caption PES ahead of the packet whose PTS is due.
  A cue's end emits an empty page composition, which clears the screen.

Extraction needs the lavfi `movie` source: this image's ffmpeg has no `subcc` filter,
but `movie=<path>[out0+subcc]` works, and it cannot take a URL — so a feeder ffmpeg
re-muxes the device playlist onto stdout and the extractor reads `/dev/stdin`.

### Dispatcharr note

Dispatcharr's **Proxy** profile rebuilds PSI from its own template and forwards only
the PIDs it knows about, so it drops the caption PID. Channels pointing at this bridge
need the **FFmpeg** profile (`-map 0 -max_interleave_delta 100K -c copy -f mpegts`),
which passes the subtitle through. `jellyfin-ffmpeg` against
`/proxy/ts/stream/<uuid>` should then report `h264, aac, dvb_subtitle`.

`/healthz` shows per-session `text` (the cue currently on screen) and `injected`
(caption PES emitted) — the fastest way to tell "no captions in this programme" from
"the extractor broke".

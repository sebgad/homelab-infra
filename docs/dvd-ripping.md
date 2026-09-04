# Ripping TV DVDs into the Jellyfin library

Turns a season box set into per-episode MKVs named the way the Jellyfin library
already expects, and drops them on the NFS server.

- Scripts: [scripts/dvd-rip-episodes.sh](../scripts/dvd-rip-episodes.sh) to rip,
  [scripts/dvd-check-library.sh](../scripts/dvd-check-library.sh) to check a
  disc against the library first
- Runs on: the **desktop**, not the NFS server — 12 threads against the
  server's 2, and `libdvdcss` is already installed there
- Lands in: `kubernetes/jellyfin/media/Shows/<show>/Season NN` on `nfs-server`

Written for the Good Wife Season 02 restore, where the season was lost beyond
the ZFS retention horizon, but the defaults are all flags.

Note that circumventing a DVD's CSS protection is restricted under German law
(§95a UrhG) even when copying a disc you own — worth knowing before this runs
on a commercial pressing.

## One-time setup

```fish
sudo pacman -S handbrake-cli
```

`jq`, `rsync`, `eject` and `libdvdcss` are already present.

## Ripping a disc

Always dry-run first. It scans the disc, prints which titles it thinks are
episodes and what they will be named, and lists the audio layout — without
starting the encoder:

```fish
./scripts/dvd-rip-episodes.sh --dry-run --start-episode 1
```

The scan takes about 35 seconds. Check three things in that output:

1. **The episode count matches the disc.** A four-episode disc that reports
   five has probably kept the "play all" title; one that reports three has
   dropped a short episode. Adjust `--min-minutes` / `--max-minutes`.
2. **The audio track is the one you want.** The default `--audio-tracks 1,1`
   encodes source track 1 twice — once as 5.1, once downmixed to stereo, which
   is what the other seasons carry. On a German R2 pressing track 1 is often
   German 2.0 and the English 5.1 sits on track 2; pass `--audio-tracks 2,2`
   then.
3. **The episode numbering starts where you expect.**

The script refuses outright when the disc's volume label names a different
season than `--season`. Box sets stamp it in (`GOOD_WIFE_S1_D1`), and grabbing
the wrong disc out of a stack of six is a quiet failure — the episodes encode
perfectly and land under the season you asked for, wearing the wrong numbers.
That is precisely the mess a restore exists to undo. Pass `--force-season` only
if the label itself is wrong.

If a disc carries no season in its label, fall back to runtimes: episodes you
already hold match the disc titles to within a second, which is enough to tell
one disc from another.

Then run it for real:

```fish
./scripts/dvd-rip-episodes.sh --start-episode 1 --iso-archive --deliver
```

For discs 2 and onward, drop `--start-episode` entirely — the script saves a
counter and continues from it, so disc 2 picks up at the next episode number:

```fish
./scripts/dvd-rip-episodes.sh --iso-archive --deliver
```

The disc ejects when the encode finishes. Expect roughly 10–20 minutes per
episode on the Ryzen 5 3600, so a four-episode disc is about an hour.

## Fully unattended

With the units below, the whole job is: insert disc, walk away, and it ejects
when it is done. Repeat six times.

`/etc/systemd/system/dvd-autorip.service`:

```ini
[Unit]
Description=Rip an inserted TV DVD into the Jellyfin library

[Service]
Type=oneshot
User=Sebastian
Group=Sebastian
# --auto is --deliver --iso-archive plus eject-at-end. It takes no episode
# number, which is the whole point of the saved counter: every disc after the
# first needs no arguments.
ExecStart=/home/Sebastian/Programmierprojekte/homelab-infra/scripts/dvd-rip-episodes.sh --auto
# The encode is a long low-priority background job; keep the desktop usable.
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=infinity
```

`/etc/udev/rules.d/99-dvd-autorip.rules`:

```udev
# Fires when a data DVD is inserted in sr0. SYSTEMD_WANTS hands the work to
# systemd rather than running the encode from a udev RUN+= (udev kills
# long-running RUN children).
ACTION=="change", KERNEL=="sr0", ENV{ID_CDROM_MEDIA_DVD}=="1", \
  ENV{ID_CDROM_MEDIA_TRACK_COUNT_DATA}=="1", \
  TAG+="systemd", ENV{SYSTEMD_WANTS}+="dvd-autorip.service"
```

Load them:

```fish
sudo systemctl daemon-reload
sudo udevadm control --reload-rules
```

Seed the counter once before the first disc, since the automated run has no
way to be told where the season starts:

```fish
echo 1 > ~/dvd-rips/.next-episode-The_Good_Wife-s1
```

The unit's `--auto` inherits the script's default season (currently **1**), and
the counter file is per season. Ripping a different season unattended means
adding `--season N` to `ExecStart` and seeding that season's counter instead.

Watch a run with `journalctl -fu dvd-autorip.service`.

## Ripping from an image instead of a disc

`--device` takes a `.iso` as readily as `/dev/sr0`, so an archived image
re-extracts without the physical disc:

```fish
./scripts/dvd-rip-episodes.sh --device ~/dvd-rips/iso/GOOD_WIFE_S2_D1.iso \
  --season 2 --start-episode 1 --deliver
```

The ISO archive step and the eject are both skipped automatically when the
source is already a file.

One caveat specific to CSS: `--iso-archive` uses `dd`, which copies only the
user data area. A CSS disc keeps its **disc key in the lead-in**, which is not
sector-addressable and therefore not in the image. libdvdcss cannot do the
drive key exchange against a file, so it falls back to cracking title keys from
known plaintext. That normally just works. If an image stalls, force it with
`env DVDCSS_METHOD=title`.

## Ripping a whole box set

Batch mode takes a directory of images, orders them by the season and disc
numbers in each filename, and numbers episodes per season:

```fish
./scripts/dvd-rip-episodes.sh --iso-dir ~/dvd-rips/iso --dry-run
./scripts/dvd-rip-episodes.sh --iso-dir ~/dvd-rips/iso --deliver
```

The dry run prints the whole plan — every image, every title, every resulting
filename, and which episodes it will skip — before anything is encoded.

Episode numbers are derived by counting episodes on the preceding discs, which
only works if a season's images are all present and start at disc 1. A partial
season is refused rather than guessed at:

```
[ERROR] season 1 starts at disc 5, not disc 1: 5 6
[ERROR] pass --season-start 1:<first episode on disc 5>
```

`--season-start 1:17` then supplies the missing anchor, and is repeatable
across seasons.

If a disc fails to scan, the rest of that season is skipped. Its episode count
is unknown at that point, so every later disc in the season would be misnumbered
— better to stop than to misfile silently.

## Delivering what is already staged

`--deliver-only` pushes finished episodes to the server without reading a disc
or encoding anything. It needs no season argument — the staging directory names
carry it — and it delivers every staged season of `--show`:

```fish
./scripts/dvd-rip-episodes.sh --deliver-only --dry-run
./scripts/dvd-rip-episodes.sh --deliver-only
```

Use it when a delivery failed on a run whose encode succeeded, when the server
was down while you were ripping, or to push a batch that was deliberately
encoded offline.

Delivery is idempotent: `rsync --ignore-existing` never overwrites an episode
the library has already accepted, so running it twice costs a file-list
comparison and nothing else.

Related: delivery is no longer gated on this run having encoded something. It
used to be, which meant a failed delivery could never be retried — the re-run
found the files already staged, encoded nothing, and skipped delivery on a zero
count. The episodes stayed on the desktop with no way to push them short of a
manual rsync.

## Is this disc already in the library?

`dvd-check-library.sh` answers that without ripping anything. It scans a disc
or an image, reads the runtimes of the library's episodes off the NFS server,
and reports which of the disc's episodes are already there:

```fish
./scripts/dvd-check-library.sh
./scripts/dvd-check-library.sh --device ~/dvd-rips/iso/THE_GOOD_WIFE_S2_D1.iso
./scripts/dvd-check-library.sh --iso-dir ~/dvd-rips/iso
```

```
[INFO] source: THE_GOOD_WIFE_S2_D1 (11 titles, 4 of them episodes) - label says season 2, disc 1
        title 5   41:39  ->  present: The Good Wife S02E01.mkv  (0.6s apart)
        title 6   41:30  ->  present: The Good Wife S02E02.mkv  (0.2s apart)
        title 7   41:53  ->  present: The Good Wife S02E03.mkv  (0.2s apart)
        title 8   41:39  ->  present: The Good Wife S02E04.mkv  (0.5s apart)
[INFO] best match: season 2, episodes 1-4 (4 of 4 titles matched)
[INFO] all 4 episode(s) are already in the library
```

The exit status is the answer, so a stack of discs can be worked through
without reading the output: **0** every episode present, **10** something
missing, **1** the check failed. Nothing is written to the server and nothing
is encoded.

This is read-only and takes about three seconds for one disc, most of it the
HandBrake scan. A whole box set of six images against all seven seasons is
about twenty.

### How it identifies a disc

It does not use the disc label, and it does not need to know which disc of the
season it is holding — that is the point, since the label is exactly what is
missing when you are staring at an unlabelled disc. It matches on **runtime**:
HandBrake keeps a DVD title's runtime through the encode, so a library episode
and the disc title it came from agree to a fraction of a second. Every one of
the 24 season-2 episodes matched its disc title within 0.9 s.

A single runtime proves nothing, though. Episodes are cut to the same broadcast
slot, so they collide constantly — within the 2 s window, seven episodes of
season 2 share the runtime of one title on disc 1. Checked title by title, a
season-2 disc "matches" three season-3 episodes.

So the disc is matched **as a whole**. Its titles, in disc order, are slid over
every season of the library, and the offset where the run lines up best wins.
An offset is only accepted if at least half the titles match *and* the matches
outnumber the mismatches. Both bars matter: held against season 3 alone, disc 1
of season 2 matches two of four episodes on runtime, and it is the second bar
that throws that out.

That is also how the report knows to say *season 2, episodes 1–4* — which
answers "which disc is this?" as a side effect, and gives you the
`--start-episode` for the rip.

When the evidence is thin the script errs towards reporting an episode
**missing**. Being wrong that way costs a re-scan, and the rip script skips the
episode by name anyway; being wrong the other way means never ripping an
episode you do not actually have, which is the failure the restore exists to
undo.

### Reading the runtimes cheaply

Durations come out of the Matroska headers, not the video. The first 64 KB of
an MKV carries the Segment Info, where the duration lives, so one `ssh` call
streams the head of every file in a season and `ffprobe` runs on the desktop —
the NFS server has no `ffprobe`, and with two cores it would be a poor place
for one. That is about a second per season instead of reading half a terabyte.

Two consequences worth knowing:

- Only `.mkv` is probed. An MP4 keeps its duration in the `moov` atom, which
  sits at the *end* of the file unless it was written faststart, so reading
  from the front would find nothing and quietly report the episode missing.
  Chernobyl in this library is flat `.mp4` and is not checkable this way.
- The show must be laid out as `Season NN` directories, which is what
  `dvd-rip-episodes.sh` writes. A show filed flat is refused rather than
  reported as empty.

### Versus the rip script's own pre-flight

They answer different questions and both are worth having. The rip script's
pre-flight (below) asks *by episode number* — it already knows which numbers it
is about to assign, so it just lists the season and skips names it finds. That
is the right check once you know where the disc belongs.

`dvd-check-library.sh` asks *by content*, before you know that. Use it on an
unlabelled disc, on a box set you are not sure you already ripped, or to
confirm a season really is complete before trusting it.

## The library pre-flight

Before encoding, both modes ask the NFS server which episodes that season
already holds and skip those titles entirely. Without it, re-running a box set
re-encodes everything and then discards the result at the rsync
(`--ignore-existing`) — tens of hours of CPU for nothing.

A failed lookup **stops the run** rather than falling back to encoding
everything. `--no-preflight` overrides that when the server is unreachable and
you genuinely want a local-only rip.

## How titles become episodes

A season disc holds each episode as its own DVD title, alongside extras and
usually a "play all" title covering the whole disc. The script keeps only
titles whose runtime lands between `--min-minutes` and `--max-minutes`, which
drops the featurettes below the window and the play-all above it. PAL discs run
4% faster than the NTSC runtime, so a 44-minute episode arrives as roughly 42
minutes — the 35–70 default covers both.

Pressings also expose the same episode more than once through alternate angles
or chapter-play entries. Two titles matching to the second are treated as the
same programme and only the first is kept.

Episode numbers follow disc order, which is reliable for a season box set but
worth confirming in the dry run.

One implementation note worth keeping: every `HandBrakeCLI` and `ssh` call in
the script is given `</dev/null` (or `ssh -n`). Both read standard input, and
both run inside `while read` loops. Without that redirect they consume the
loop's own input, and every second disc — or every second episode — vanishes
with no error printed at all.

## Why `--iso-archive`

The MKVs are a derived artifact. `--iso-archive` also writes a raw image of the
disc to `~/dvd-rips/<show> Season NN/iso/`, so a future loss re-encodes from
the image instead of hunting down the physical box. About 7 GB per disc.

These ISOs stay on the desktop by default and are **not** in the ZFS backup
chain — move them somewhere under `kubernetes/` if you want the nightly
[zfs-autobackup](zfs-backup-job-monitoring.md) job to carry them.

## Why the GOP is pinned

The encode passes `--encopts keyint=150:min-keyint=150:scenecut=0`, and that is
load-bearing rather than a tuning preference.

Jellyfin direct-plays these files by remuxing (`-codec:v copy`), so it can only
start an HLS segment on a keyframe it finds in the file — but it advertises a
playlist of uniform 6s segments no matter where those keyframes actually land.
x264's defaults (`keyint=250`, scenecut on) scatter keyframes 1-10s apart, so
the real segments drift from the advertised grid: about 9s of drift inside the
first minute. Playback survives ten or so minutes, then the player can no
longer match its playhead to a segment, loops on one adjacent pair at ~20
requests a second, and after 40-90s gives up and renegotiates — which is what a
mid-episode stall looks like from the sofa.

150 frames is 6s at PAL 25fps, matching Jellyfin's segment length exactly. An
NTSC source needs `--keyint 180` (29.97fps) or `--keyint 144` (23.976fps).
`min-keyint` and `scenecut=0` are what make the grid strict: `keyint` alone is
only an upper bound, and a scene change would still insert a keyframe between
two boundaries.

Worked example, from The Good Wife S02E03 - a 2513s episode. Jellyfin's
playlist advertises 418 segments, one per 6s of runtime. ffmpeg, cutting only
on the keyframes that file actually has, produces **301**. Around 22:41 three
consecutive 10s GOPs push the real segments to 8.7s, 10.3s and 13.0s, so
consecutive grid indices keep landing inside content the player already holds,
the buffer stops advancing, and it re-requests the same pair ~7,500 times
before giving up. The layout is baked into the file, which is why the stall
lands on the same timestamp on every playthrough.

Episodes ripped before this was pinned still have irregular keyframes and have
to be re-encoded to be fixed; nothing can repair them in place.

### What does NOT fix it: disabling remuxing (tried 2026-09-01)

Switching off "Allow video playback that requires remuxing" for the Jellyfin
users looks like it should force a re-encode, and it does not. It flips the
media source's `SupportsDirectStream` to false, but Jellyfin still
stream-copies the video *inside* the HLS transcode pipeline whenever the
client's profile accepts H.264 - so ffmpeg still emits `-codec:v:0 copy`,
keyframes stay irregular, and the stall is unchanged. Verified on the live
server: playback negotiated at 20:19 and 20:24 with the flag off still ran
`codec:v:0 copy`, and the segment storm continued (segments 306 and 308 each
fetched ~7,500 times).

The setting is per-user and lives in Jellyfin's database, not in this repo. It
was reverted on 2026-09-01, so both users are back to allowing remuxing - do
not reach for it again, it buys nothing.

What would actually force a re-encode is a *bitrate* ceiling below the source
video bitrate (1.82 Mbps for these rips), since that is what makes Jellyfin's
stream-copy check fail. For a LAN client that ceiling comes from the client's
own quality setting, not from server policy. Re-encoding the files remains the
real fix.

## When the season is complete

Trigger a Jellyfin library scan, then confirm the season reads back with the
same episode count as the others. The next nightly `backup-kubernetes` run
snapshots the media dataset — it has been unchanged since 2026-05-03, so the
new files will produce the first fresh snapshot in months.

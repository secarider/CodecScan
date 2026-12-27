![CodecScan logo](Carol.png)

# CodecScan

**A lightweight, read-only media collection auditor for Linux.**

Originally developed as a standalone companion to [THE_FACTORY](https://github.com/secarider/The_Factory), CodeScan uses FFprobe to inspect video collections without modifying the original media.

- Scan a single folder or an entire collection recursively.
- Report video and audio codecs, runtimes, subtitle tracks, and series/season inconsistencies.
- Detect embedded subtitles that extend beyond the audio/video runtime.
- Save, reopen, search, and compare TSV audit reports.

## Getting Started

Requires Bash, Python 3, and FFprobe (included with FFmpeg). On Debian, Ubuntu, or Linux Mint:

```bash
sudo apt install ffmpeg python3
chmod +x codescan.sh
./codescan.sh
```

Launch from the folder you wish to examine. Saved audits can be viewed without the original media or FFprobe.

CodeScan inspects and reports; it does not repair, convert, or re-encode your files.

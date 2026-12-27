#!/usr/bin/env bash
# CodeScan 1.1 | Standalone companion to THE_FACTORY, Linux Mint
# Keep stdin on the terminal. Descriptor 3 carries this embedded Python program.
# ============================================================================
# #MARKER: APPLICATION OVERVIEW / BASH LAUNCHER
# ============================================================================
# PURPOSE:
# CodeScan inventories video collections using FFprobe, stores a tab-separated
# audit, and presents read-only collection, series, stream, and timing reports.
#
# EXECUTION MODEL:
# This is one portable Bash file containing its Python 3 implementation.
# Bash checks Python availability, then replaces itself with Python and passes
# through all arguments. The quoted heredoc on descriptor 3 supplies the
# Python program without consuming the terminal's standard input.
#
# DEPENDENCIES:
# Python 3 and Bash are required. FFprobe is needed only to scan media;
# previously saved audits can be viewed without FFprobe or the media files.
#
# SAFETY:
# No media is renamed, remuxed, encoded, repaired, or deleted. The scan
# writes a separate audit in the working folder. A probe or timing check
# is evidence for inspection, not proof that a file plays correctly.
#
# MAINTENANCE:
# Preserve the TSV schema and distinguish unknown/incomplete timing from
# a measured zero overrun. Preserve existing prompts, colors, navigation,
# and report conventions unless a separate functional change is approved.
# The closing PYTHON delimiter must remain unindented and on its own line.
command -v python3 >/dev/null || { echo 'CodeScan requires Python 3.' >&2; exit 1; }
exec python3 /dev/fd/3 "$@" 3<<'PYTHON'
# ============================================================================
# #MARKER: PYTHON IMPLEMENTATION / STANDARD LIBRARY IMPORTS
# ============================================================================
# All Python dependencies are in the standard library. FFprobe is invoked
# as a separate process by the media inspection routines below.
import argparse, csv, json, math, os, re, shutil, subprocess, sys, tempfile, textwrap, threading, time
from pathlib import Path
from datetime import datetime
from collections import Counter, defaultdict
from statistics import median

# ============================================================================
# #MARKER: WORKING DIRECTORY / AUDIT SCHEMA / TERMINAL STATE
# ============================================================================
# ROOT is the directory from which the application was launched, not the
# directory containing the script. Store media paths relative to this root.
#
# FIELDS names the original seven-column TSV format. TIMING appends the
# packet-inspection results, measured endpoints, largest overrun, affected
# tracks, and explanatory status. Keep these names and their ordering
# stable so earlier and newer reports remain readable by the viewer.
#
# EXT is the case-insensitive suffix filter for candidate video files.
# Terminal interactivity and ANSI color are detected independently of the
# audit data; display color codes are not written into the TSV.
ROOT = Path.cwd()
FIELDS = 'File Container Duration_seconds Video Audio Subtitles Error'.split()
TIMING = ('Timing_status Video_end_seconds Audio_end_seconds Subtitle_end_seconds '
          'Subtitle_overrun_seconds Overrun_tracks Timing_note').split()
EXT = set('.mkv .mp4 .avi .mov .m4v .ts .webm .mpg .mpeg .mts .m2ts .wmv .flv .vob .ogv .mxf .3gp'.split())
TTY = sys.stdout.isatty() and sys.stdin.isatty()
COLOR = TTY and 'NO_COLOR' not in os.environ and os.getenv('TERM') != 'dumb'
CY, YE, GR, RD, NC = ['\033[' + n + 'm' if COLOR else '' for n in ('1;36','1;33','1;32','1;31','0')]
# ============================================================================
# #MARKER: TERMINAL PRESENTATION / SHARED INTERACTION HELPERS
# ============================================================================
# Keep UI rendering centralized: safe printable text, bounded display
# width, screen clearing, headers, prompts, and return navigation.
# safe() substitutes spaces for non-printable characters in display/report
# text; it is not a reversible filename escaping or path normalization
# routine. width() bounds the layout for both narrow and wide terminals.
def safe(s):
    return ''.join(c if c.isprintable() else ' ' for c in str(s))
def width():
    return max(32,min(104,shutil.get_terminal_size().columns-1))
def clear():
    if TTY and os.getenv('TERM') != 'dumb':
        print('\033[H\033[2J',end='')
def header(s):
    n=min(width(),max(48,len(s)+4))
    return CY+'='*n+'\n'+s.center(n)+'\n'+'='*n+NC
# Prompt input retains the user's terminal; always reset ANSI color afterward.
def ask(s):
    try: return input(YE+' = = > '+s+': '+GR).strip()
    finally: print(NC,end='',flush=True)
def pause():
    ask('Press ENTER To Return')
# Generic numbered menu; the caller supplies the labels and return wording.
# Both 0 and 0. are accepted by this existing menu. Invalid choices reprompt.
def menu(title,items,back='Return',note=''):
    while True:
        clear()
        print(header(title))
        if note: print('\n '+safe(note))
        print()
        for i,label in enumerate(items,1):
            print(f'{CY}     {i}){NC} {YE}{label}{NC}')
        print(f'\n{CY}     0.){NC} {YE}{back}{NC}\n')
        v=ask(f'Select Option [1-{len(items)} | 0.={back.lower()}]')
        if v in ('0','0.'): return 0
        if v in map(str,range(1,len(items)+1)): return int(v)
        print(RD+' Choose one listed option.'+NC); pause()
# ============================================================================
# #MARKER: IN-PROCESS REPORT PAGER
# ============================================================================
# Use the current terminal height to page a report. ENTER moves forward
# or returns on the final page; B moves backward. Non-interactive output
# prints the report once without trying to read paging commands.
def view(report):
    if not TTY: print(report); return
    # In-process paging avoids dependence on a particular external pager.
    rows=report.splitlines()
    step=max(3,shutil.get_terminal_size().lines-4)
    top=0
    while True:
        clear()
        print('\n'.join(rows[top:top+step]))
        end=top+step>=len(rows)
        act='Return' if end else 'Next'
        cmd=ask(f'ENTER {act} | B Back | 0. Return').lower()
        if cmd in ('0','0.','q') or (not cmd and end):return
        if cmd=='b':top=max(0,top-step)
        elif not cmd:top+=step
# ============================================================================
# #MARKER: DURATION PARSING / DISPLAY FORMATTING
# ============================================================================
# clock() renders seconds as a human-readable runtime. seconds() accepts
# only finite, positive numeric values; missing, invalid, negative, and
# zero values return None. Keep unknown data distinct from measured values.
# In particular, positive overrun detection uses this same helper.
def clock(t):
    if t is None:return 'unknown'
    mins,sec=divmod(round(t),60)
    return f'{mins//60}:{mins%60:02}:{sec:02}' if mins>=60 else f'{mins}:{sec:02}'
def seconds(v):
    try: n=float(v)
    except (ValueError,TypeError):return None
    return n if math.isfinite(n) and n>0 else None

# ============================================================================
# #MARKER: DISCOVERY AND SCAN PROGRESS / HEARTBEAT
# ============================================================================
# A background thread redraws a single progress line in interactive mode,
# with an elapsed clock even when directory discovery or probing is slow.
# The caller updates message; the context manager stops and joins the
# thread and clears the line on completion or exception. Non-TTY callers
# do not create a progress thread.
# A short discovery can finish before the first tick. A slow disk still gets a heartbeat.
class Progress:
    def __init__(self):
        self.message='Discovering media files'
        self.done=threading.Event()
    def run(self):
        start=time.monotonic()
        i=0
        while not self.done.is_set():
            line=' '+('|/-\\'[i%4])+'  '+self.message+'   '+clock(time.monotonic()-start)
            print('\r'+CY+line[:width()].ljust(width())+NC,end='',flush=True)
            self.done.wait(.15); i+=1
    def __enter__(self):
        if TTY:
            self.thread=threading.Thread(target=self.run,daemon=True); self.thread.start()
        return self
    def __exit__(self,*args):
        if TTY:
            self.done.set(); self.thread.join(); print('\r'+' '*width()+'\r',end='',flush=True)

# ============================================================================
# #MARKER: PACKET TIMING / SUBTITLE OVERRUN ANALYSIS
# ============================================================================
# PURPOSE:
# Measure the latest packet endpoint of each relevant stream on the
# container timeline. Container duration or advertised subtitle duration
# alone is insufficient to establish where an individual track ends.
#
# INPUT: media path and FFprobe's stream inventory for that file.
# OUTPUT: positional values matching TIMING, including confidence status.
#
# A/V authority comprises audio and non-attached-picture video streams.
# A file must include a picture stream for meaningful comparison. Each
# packet endpoint is PTS plus packet duration, rounded to milliseconds.
# Only when all relevant A/V timing is trustworthy is a subtitle's
# latest endpoint compared against the later A/V endpoint.
#
# Incomplete measurements must remain visible. A blank overrun is not a
# finding of no overrun. This is advisory analysis, never a repair.
# Metadata durations can repeat the container duration on every subtitle track.
# Compare absolute packet ends on the same timeline, including each cue's duration.
PACKET_TIMEOUT=120
def subtitle_timing(p,inventory):
    # Collect stream indices rather than relying on stream order or tags.
    # Cover art and other attached pictures are excluded from video authority.
    av={s['index']:s['codec_type'] for s in inventory
        if s.get('codec_type')=='audio' or
        (s.get('codec_type')=='video' and not s.get('disposition',{}).get('attached_pic'))}
    subs={s['index']:s for s in inventory if s.get('codec_type')=='subtitle'}
    if 'video' not in av.values():raise ValueError('No picture stream for timing comparison')
    ends={}; starts={}; uncertain=set()
    cmd=['ffprobe','-v','error','-show_packets','-show_entries',
         'packet=stream_index,pts_time,duration_time,size','-of','compact=p=1:nk=0',str(p)]
    # A separate, bounded packet scan avoids holding the full packet listing
    # in memory; stderr is retained in temporary storage for error evidence.
    # Stream the packet list instead of retaining hundreds of thousands of rows.
    expired=threading.Event()
    with tempfile.TemporaryFile() as errors, subprocess.Popen(cmd,stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,stderr=errors) as proc:
        # The wall-clock watchdog kills a packet probe that exceeds its
        # configured budget. Cleanup below also covers early exceptions.
        def stop():
            if proc.poll() is None:
                expired.set(); proc.kill()
        timer=threading.Timer(PACKET_TIMEOUT,stop)
        timer.start()
        try:
            for line in proc.stdout:
                if not line.startswith(b'packet|'):continue
                packet=dict(part.split(b'=',1) for part in line.rstrip().split(b'|')[1:] if b'=' in part)
                idx=int(packet[b'stream_index'])
                if idx not in av and idx not in subs:continue
                # MP4 timed text can include empty two-byte clearing samples.
                if idx in subs and subs[idx].get('codec_name')=='mov_text' and packet.get(b'size')==b'2':
                    continue
                # A packet without a usable timestamp/duration makes its
                # stream uncertain; other valid measurements are retained.
                try:
                    start=float(packet[b'pts_time']); dur=float(packet[b'duration_time'])
                    if not math.isfinite(start+dur) or dur<=0:raise ValueError()
                except (ValueError,KeyError):
                    uncertain.add(idx); continue
                # Retain only the furthest endpoint per stream. For subtitles,
                # also retain the start of the particular latest-ending cue.
                end=round((start+dur)*1000)
                if end>ends.get(idx,-math.inf):
                    ends[idx]=end
                    if idx in subs:starts[idx]=round(start*1000)
            rc=proc.wait()
        # Close out the watchdog/process before interpreting probe results.
        finally:
            timer.cancel()
            if proc.poll() is None:proc.kill(); proc.wait()
            timer.join()
        if expired.is_set():raise ValueError(f'Packet scan exceeded {PACKET_TIMEOUT}s')
        errors.seek(0)
        msg=errors.read(320).decode(errors='replace').strip()
        if rc or msg:raise ValueError(msg or f'Packet scan exit {rc}')
    # Streams with no usable endpoint are also uncertain, even if FFprobe
    # returned successfully. Output units are seconds, with millisecond detail.
    uncertain.update((av.keys()|subs.keys())-ends.keys())
    def last(kind):
        return max((ends[i] for i in av if av[i]==kind and i in ends),default=None)
    def stamp(ms):return '' if ms is None else f'{ms/1000:.3f}'
    video_end,audio_end=last('video'),last('audio')
    sub_end=max((ends[i] for i in subs if i in ends),default=None)
    note=''
    if uncertain:
        note='Missing packet timing on '+', '.join(f'#{i}' for i in sorted(uncertain))
    # A/V uncertainty prevents a trustworthy overrun calculation. Individual
    # subtitle issues can leave the check incomplete even when an overrun
    # was measured on another track. Zero is written only for a clean check.
    excess=None; details=[]
    if not uncertain.intersection(av):
        limit=max(ends[i] for i in av)
        for i,s in subs.items():
            if i not in ends or ends[i]<=limit:continue
            lang=safe(s.get('tags',{}).get('language','und'))
            codec=safe(s.get('codec_name','unknown'))
            extra=ends[i]-limit
            details.append(f'#{i} {lang} {codec}   {stamp(starts[i])} to {stamp(ends[i])}s   +{stamp(extra)}s')
            excess=max(excess or 0,extra)
        if not uncertain and not details:excess=0
    status='Incomplete' if uncertain else 'Checked'
    return [status,stamp(video_end),stamp(audio_end),stamp(sub_end),stamp(excess),' | '.join(details),note]

# ============================================================================
# #MARKER: PER-FILE FFPROBE / STREAM INVENTORY
# ============================================================================
# probe() is the shared read-only measurement entry point for one file.
# The metadata pass uses FFprobe JSON streams and format information with
# a separate 60-second timeout. The raw container duration is retained.
#
# Exclude attached-picture streams from the video list; retain all
# recognized video, audio, and subtitle descriptions in track order.
# The stable ' | ' separator supports downstream per-track reporting.
#
# If enabled and subtitles exist, run the packet timing inspection.
# A timing failure retains the successful metadata row and an incomplete
# status; a metadata failure instead returns a complete-shaped error row
# so that the remaining files in the collection can still be processed.
def probe(p,check_timing=True,progress=None):
    name=str(p.relative_to(ROOT))
    try:
        run=subprocess.run(['ffprobe','-v','error','-show_streams','-show_format','-of','json',str(p)],
                           stdin=subprocess.DEVNULL,capture_output=True,timeout=60,check=True)
        data=json.loads(run.stdout)
        tracks=defaultdict(list)
        for s in data.get('streams',[]):
            kind=s.get('codec_type')
            disp=s.get('disposition',{})
            codec=s.get('codec_name','unknown'); profile=s.get('profile','')
            lang=s.get('tags',{}).get('language','und')
            suffix=f"{lang} Default={disp.get('default',0)}"
            if kind=='video' and not disp.get('attached_pic'):
                value=f"{codec} {profile} {s.get('width')}x{s.get('height')} {s.get('pix_fmt','')} Level={s.get('level')}"
            elif kind=='audio': value=f"{codec} {profile} {s.get('channels')}ch {suffix}"
            elif kind=='subtitle': value=f'{codec} {suffix}'
            else: continue
            tracks[kind].append(value)
        # Assemble the original seven fields before attaching timing evidence.
        # Do not infer a clean timing result from a skipped packet scan.
        fmt=data.get('format',{})
        row=[name,fmt.get('format_name',''),fmt.get('duration','')]+[' | '.join(tracks[k]) for k in ('video','audio','subtitle')]+['']
        if not tracks['subtitle'] or not check_timing:
            return row+['Not checked' if tracks['subtitle'] else 'No subtitles']+['']*(len(TIMING)-1)
        if progress:progress.message=progress.message.replace('Probing','Subtitle packets')
        try:return row+subtitle_timing(p,data['streams'])
        except (OSError,ValueError,KeyError,OverflowError,TypeError) as e:
            return row+['Incomplete']+['']*(len(TIMING)-2)+[safe(e)[:400]]
    except subprocess.CalledProcessError as e:
        msg=e.stderr.decode(errors='replace').strip() or f'FFprobe exit {e.returncode}'
    except (ValueError,OSError,subprocess.TimeoutExpired) as e:msg=str(e)
    return [name,'','','','','',safe(msg)[:500]]+['Probe failed']+['']*(len(TIMING)-1)

# ============================================================================
# #MARKER: MEDIA DISCOVERY / SCAN CONFIRMATION / TSV EXPORT
# ============================================================================
# scan(recursive) discovers regular video files under ROOT. It performs
# a single sorted inventory, does not traverse linked directories and
# excludes symlinked files. Discovery errors are disclosed on screen.
#
# A timestamped report name is allocated with a numeric suffix if occupied.
# The operator chooses whether to perform the optional packet checks and
# confirms before the output is opened. Only report files are written.
#
# A separately named .tsv.partial receives each completed row and is
# flushed after each file. The completed audit is published after scanning
# using exclusive destination reservation and replacement of that
# reservation; a previously occupied final destination is not overwritten.
# If interrupted or publication fails, the existing error path reports
# the partial file rather than claiming a clean completion.
def scan(recursive):
    if not shutil.which('ffprobe'):raise ValueError('Scanning requires ffprobe. Saved audits can still be viewed.')
    paths=[]; skipped=[]
    with Progress() as progress:
        for base,dirs,names in os.walk(ROOT,onerror=lambda e: skipped.append(str(e)),followlinks=False):
            if not recursive:dirs.clear()
            for name in names:
                f=Path(base)/name
                if f.suffix.lower() in EXT and not f.is_symlink() and f.is_file():
                    paths.append(f); progress.message=f'Discovering media   {len(paths):,} found'
        paths.sort()
    if skipped:
        for e in skipped:print(YE+safe(e)+NC)
        print(YE+' Some folders could not be read. Results will be incomplete.'+NC)
    if not paths:raise ValueError('No matching video files found in this scope.')
    # Timestamp is in local time. Treat any existing file or symbolic link
    # at the proposed final report name as an occupied destination.
    stem='Media_Codec_Audit_'+datetime.now().strftime('%Y%m%d_%H%M%S')
    dest=ROOT/(stem+'.tsv')
    i=1
    while dest.exists() or dest.is_symlink():
        dest=ROOT/(stem+'_'+str(i)+'.tsv'); i+=1
    print(f'\n Files found   {len(paths):,}\n Report        {safe(dest)}')
    print(' Subtitle timing reads all packets in files with embedded subtitles and can take longer.')
    choice=ask('Check Subtitle Overruns [Y/n | 0.=return]').lower()
    if choice not in ('','y','yes','n','no'):return None
    check_timing=choice not in ('n','no')
    if ask('Begin Scan [Y/n]').lower() not in ('','y','yes'):return None
    # Use exclusive creation for the partial report as well. The saved data
    # can represent failed probes; scan completion is not universal success.
    partial=dest.with_suffix('.tsv.partial')
    with partial.open('x',encoding='utf-8',newline='') as out:
        writer=csv.writer(out,delimiter='\t')
        writer.writerow(FIELDS+TIMING)
        try:
            with Progress() as progress:
                found=0
                overrun_column=len(FIELDS)+TIMING.index('Subtitle_overrun_seconds')
                for i,p in enumerate(paths,1):
                    progress.message=f'Probing {i:,} / {len(paths):,}    {(i-1)/len(paths):.1%} complete'
                    if check_timing:progress.message+=f'   Overruns {found:,}'
                    record=probe(p,check_timing,progress)
                    writer.writerow(record); out.flush()
                    if seconds(record[overrun_column]):found+=1
        except (KeyboardInterrupt,OSError):
            print(YE+'\n Incomplete audit   '+safe(partial)+NC); raise
    # Reserve the destination exclusively, including on exFAT/NTFS.
    try:
        with dest.open('x'):pass
        partial.replace(dest)
    except OSError:
        print(YE+' Saved scan data at   '+safe(partial)+NC)
        raise
    print(GR+f' Scan complete   {len(paths):,} / {len(paths):,}   100%'+NC)
    if check_timing:print(YE+f' Files with subtitle overruns   {found:,}'+NC)
    return dest

# ============================================================================
# #MARKER: SAVED TSV READER / LEGACY FORMAT COMPATIBILITY
# ============================================================================
# load(path) reads both the original seven-field audit and the extended
# timing format. Accept UTF-8 with or without a leading byte-order mark.
# Validate required headers and reject short/extra-field records or
# empty paths. Absent timing data in older reports is marked Not checked.
#
# This path does not open the original media or invoke FFprobe. Every
# returned record has the same keys, so the report engine can work offline.
# Reporting reads the existing seven-column codescan.sh format without media access.
def load(path):
    result=[]
    with path.open(encoding='utf-8-sig',newline='') as f:
        reader=csv.DictReader(f,delimiter='\t',strict=True)
        if not set(FIELDS).issubset(reader.fieldnames or []):
            raise ValueError('Expected a CodeScan TSV with columns '+', '.join(FIELDS))
        for x in reader:
            if None in x or any(x[k] is None for k in FIELDS) or not x['File'].strip():
                raise ValueError(f'Incomplete audit record near line {reader.line_num}.')
            row={k:safe(x.get(k) or '') for k in FIELDS+TIMING}
            if not row['Timing_status']:row['Timing_status']='Not checked'
            result.append(row)
    if not result:raise ValueError('This audit contains no media records.')
    return result

# ============================================================================
# #MARKER: STREAM PARSING / VIDEO AND AUDIO CLASSIFICATION
# ============================================================================
# Audit rows store human-readable descriptions of each track. Split the
# stored delimiter to recover these descriptions without running FFprobe.
#
# Video distribution uses the first listed picture stream and a
# best-effort codec/bit-depth label from stored format information.
# MPEG-4 Part 2 remains grouped by codec. Audio classification uses
# the default track when present, otherwise the first audio track.
# Channel reporting uses that same preferred audio track.
#
# These classifications are summaries; they do not replace the detailed
# per-stream inventory or certify compatibility with a particular player.
def streams(x,key):return [s.strip() for s in x[key].split(' | ') if s.strip()]
def video(x):
    tracks=streams(x,'Video')
    if not tracks:return 'No video'
    s=tracks[0]; codec=s.split()[0].lower()
    name={'h264':'H.264','hevc':'H.265','mpeg4':'MPEG-4 Part 2','av1':'AV1','vp9':'VP9'}.get(codec,codec.upper())
    if codec=='mpeg4':return name
    m=re.search(r'(?:p|p0|p2)(9|10|12|14|16)(?:le|be)\b',s)
    if m:return name+' '+m[1]+'-bit'
    if re.search(r'\b(?:yuvj?\d+p|nv12|rgb24|yuyv422)\b',s):return name+' 8-bit'
    if codec in ('hevc','h264') and ' 10 ' in s:return name+' 10-bit'
    return name
def audio(x):
    tracks=streams(x,'Audio')
    if not tracks:return 'No audio'
    s=next((t for t in tracks if 'Default=1' in t),tracks[0])
    return s.split()[0].upper()
def channels(x):
    tracks=streams(x,'Audio')
    if not tracks:return ''
    s=next((t for t in tracks if 'Default=1' in t),tracks[0])
    m=re.search(r'\b\d+ch\b',s)
    return ' '+m[0] if m else ''
# ============================================================================
# #MARKER: SERIES / SEASON RECOGNITION
# ============================================================================
# Group records by episode-style identifiers derived from saved paths.
# The filename prefix provides the series label when available; otherwise
# fall back to the parent folder, accounting for a season-folder name.
# Unknown/non-episode names are excluded from series statistics but still
# contribute to the collection totals.
def groups(rows):
    result=defaultdict(lambda:defaultdict(list))
    for x in rows:
        p=Path(x['File'].replace('\\','/'))
        # Recognize the existing season/episode pattern, including its
        # supported two-episode suffix. Do not infer missing episode numbers.
        m=re.search(r'(?i)(?<![a-z0-9])S(\d{1,3})E(\d{2})(?:-?E?\d{2})?(?=$|[ ._-])',p.stem)
        if not m or int(m[2])==0:continue
        label=p.stem[:m.start()].strip(' _.-')
        if not label:
            parent=p.parent
            if re.fullmatch(r'(?i)(?:season|s)[ ._-]*\d+',parent.name):parent=parent.parent
            label=re.sub(r'(?i)[ _.-]+(?:season|s)[ _.-]*\d+$','',parent.name) or 'Unlabeled'
        result[label.replace('_',' ')][int(m[1])].append(x)
    return result
# ============================================================================
# #MARKER: DISTRIBUTION COUNTS / REPORT LAYOUT HELPERS
# ============================================================================
# Shared reporting helpers count classifications, format compact mixtures,
# wrap long lines to the terminal width, and render proportional bars.
# Percentages use the supplied record count, not the number of streams.
def tally(rows,key):
    return Counter(key(x) for x in rows)
def mix(counts):
    return ', '.join(f'{n} {s}' for s,n in counts.most_common())
def wrapped(s,indent='  '):
    return textwrap.wrap(s,width(),initial_indent=indent,subsequent_indent=indent+'  ') or ['']
def distribution(rows,func):
    c=tally(rows,func); n=len(rows)
    if not n:return ['  No successful probes.']
    size=min(20,max(len(x) for x in c))
    span=min(42,max(0,width()-size-22))
    out=[]
    for label,count in c.most_common():
        bars=max(1,round(span*count/n)) if span else 0
        out.append(f'  {label[:size]:<{size}} {count:>6,}  {count/n:6.1%}  '+CY+'#'*bars+NC)
    return out
# ============================================================================
# #MARKER: SUBTITLE TIMING REPORT / CONFIDENCE DISPLAY
# ============================================================================
# overrun() returns a positive measured overrun or None. timing_lines()
# formats one file's evidence and explicitly shows unknown endpoints.
# timing_report() counts fully checked, incomplete and untested records
# separately; measured overruns are shown largest first.
#
# The detailed viewer can also show incomplete checks with no detected
# overrun. Do not treat these as equivalent to a fully checked file.
def overrun(x):
    return seconds(x.get('Subtitle_overrun_seconds'))
def timing_lines(x):
    if not x['Subtitles']:return []
    lines=wrapped('Timing    '+(x['Timing_status'] or 'Not checked'),'    ')
    if x['Video_end_seconds'] or x['Audio_end_seconds']:
        container=seconds(x['Duration_seconds'])
        if container:lines+=wrapped(f'Container duration {container:.3f}s','    ')
        def endpoint(k):
            if k=='Audio' and not x['Audio']:return 'no audio'
            value=x[k+'_end_seconds']
            return value+'s' if value else 'unknown'
        lines+=wrapped('Video end '+endpoint('Video')+'   Audio end '+endpoint('Audio')+
                       '   Latest subtitle end '+endpoint('Subtitle'),'    ')
    for cue in streams(x,'Overrun_tracks'):lines+=wrapped(cue,'    ')
    if x['Timing_note']:lines+=wrapped(x['Timing_note'],'    ')
    return lines
def timing_report(rows,include_incomplete=False):
    sub=[x for x in rows if x['Subtitles'] and not x['Error']]
    flagged=sorted((x for x in sub if overrun(x)),key=overrun,reverse=True)
    full=sum(x['Timing_status']=='Checked' for x in sub)
    partial=[x for x in sub if x['Timing_status']=='Incomplete']
    missed=len(sub)-full-len(partial)
    lines=wrapped(f'{len(sub):,} subtitled files   {full:,} checked   {len(partial):,} incomplete   {missed:,} not checked')
    if missed:lines+=wrapped('A new scan with packet checks is needed for files without timing data.')
    if full or partial:
        lines+=wrapped('Compared with the later of the video and audio packet ends. Times in seconds.')
        lines+=wrapped('Each listed track shows the cue ending latest and its overrun.')
    if flagged:
        lines+=['',YE+f'  Files with subtitle overruns   {len(flagged):,}'+NC]
    elif full:
        lines+=wrapped('No overruns found in fully checked files.')
    for x in flagged:
        lines+=['']+wrapped(x['File'])+timing_lines(x)
    if partial:
        if include_incomplete:
            for x in partial:
                if not overrun(x):lines+=['']+wrapped(x['File'])+timing_lines(x)
        else:lines+=wrapped('Incomplete timings are listed in the Subtitle Overruns viewer.')
    return lines

# ============================================================================
# #MARKER: COLLECTION AUDIT SUMMARY
# ============================================================================
# Compile the high-level report from saved TSV records only. Exclude
# failed metadata probes from codec, runtime and series calculations;
# retain the failure count in the collection totals.
#
# Report sections:
#   1. Overall health, known container runtime and missing data.
#   2. Video codec/bit-depth distribution.
#   3. Audio codec distribution (default track or first track).
#   4. Series/season consistency of the existing classifications.
#   5. Subtitle packet-timing findings and coverage.
#
# Runtime totals intentionally use recorded container durations. None of
# these metadata summaries is a decode or playback integrity test.
def summary(path,rows):
    valid=[x for x in rows if not x['Error']]
    durations=[seconds(x['Duration_seconds']) for x in valid]
    total=sum(v for v in durations if v is not None)
    bad=len(rows)-len(valid)
    sections=[header('CODESCAN  /  MEDIA AUDIT')]+wrapped(path.name)
    def section(n,s):
        sections.extend(['',CY+f' {n}) '+NC+YE+s+NC])
    section(1,'Overall Collection Health')
    sections.extend([f'  Files examined       {len(rows):,}', '  Probe failures       '+(RD if bad else GR)+str(bad)+NC,
        f'  Known runtime        {total/3600:,.2f} hours  ({total/86400:.2f} days)',
        f'  Unknown durations    {durations.count(None)}',
        f'  Missing video/audio  {sum(not x["Video"] for x in valid)} / {sum(not x["Audio"] for x in valid)}',
        f'  Multiple audio       {sum(len(streams(x,"Audio"))>1 for x in valid):,} files',
        f'  Embedded subtitles   {sum(bool(x["Subtitles"]) for x in valid):,} files'])
    hits=sum(bool(overrun(x)) for x in valid)
    attempted=sum(x['Timing_status'] in ('Checked','Incomplete') for x in valid)
    if attempted:
        sections.append('  Subtitle overruns    '+(YE if hits else CY)+f'{hits:,} flagged'+NC+'   See section 5')
        incomplete=sum(x['Timing_status']=='Incomplete' for x in valid)
        if incomplete:sections.append(YE+f'  Incomplete checks    {incomplete:,}'+NC)
    elif any(x['Subtitles'] for x in valid):
        sections.append(YE+'  Subtitle timing      Not checked'+NC)
    sections+=wrapped('Runtime totals use container durations. Playback and integrity were not tested.')
    section(2,'Video Codec Distribution')
    sections+=wrapped('First video stream per successful probe. MPEG-4 Part 2 grouped by codec.')+distribution(valid,video)
    section(3,'Audio Codec Distribution')
    sections+=wrapped('Default audio track, falling back to the first track.')+distribution(valid,audio)
    section(4,'Series Consistency')
    g=groups(valid)
    count=sum(len(l) for a in g.values() for l in a.values())
    sections+=wrapped(f'{count:,} numbered files in {len(g)} series. Other files count in the totals above.')
    sections+=wrapped('Compares video codec and bit depth, audio codec and channels.')
    # Distinguish differing profiles within a season from changes between
    # seasons, and label a one-file series separately.
    for name,ss in sorted(g.items()):
        allrows=[x for l in ss.values() for x in l]
        vk=lambda x:video(x)
        ak=lambda x:audio(x)+channels(x)
        vc,ac=tally(allrows,vk),tally(allrows,ak)
        mixed=[f'S{k:02}' for k,l in sorted(ss.items()) if len(tally(l,vk))>1 or len(tally(l,ak))>1]
        state='Mixed within '+', '.join(mixed) if mixed else ('Changes by season' if len(vc)+len(ac)>2 else 'Consistent')
        if mixed and len(ss)>1:
            signatures={frozenset((vk(x),ak(x)) for x in l) for l in ss.values()}
            if len(signatures)>1:state='Varies by season / '+state
        if len(allrows)==1:state='Single file'
        sections+=['',CY+'  '+name+NC+f'  ({len(allrows)})  '+(GR if state=='Consistent' else YE)+state+NC]
        sections+=wrapped(mix(vc),'    ')+wrapped(mix(ac),'    ')
    section(5,'Subtitle Overruns')
    sections+=timing_report(rows)
    return '\n'.join(sections)

# ============================================================================
# #MARKER: SAVED AUDIT PICKER / FILE NAVIGATION
# ============================================================================
# List TSV files in ROOT, newest modification time first. Support page
# navigation, numeric selection, or an explicitly supplied existing path
# (including an audit stored elsewhere). A blank or return selection
# cancels the picker. The TSV reader validates the chosen file later.
def pick():
    files=sorted((p for p in ROOT.glob('*.tsv') if p.is_file()),key=lambda p:p.stat().st_mtime,reverse=True)
    page=0; n=max(3,shutil.get_terminal_size().lines-10)
    while True:
        clear(); print(header('OPEN SAVED AUDIT'))
        print('\n '+safe(ROOT)+'\n')
        for i,p in enumerate(files[page:page+n],page+1):
            print(CY+f'  {i:3}) '+NC+YE+safe(p.name)+NC)
        if not files:print('  No local TSVs. Enter the path to a saved report.')
        if len(files)>n:print('\n  N Next   B Back')
        v=ask('Number or TSV path | 0. Return')
        if v in ('0','0.',''):return None
        if v.lower()=='n':page=page+n if page+n<len(files) else page;continue
        if v.lower()=='b':page=max(0,page-n);continue
        if v.isdecimal() and len(v)<=8 and 1<=int(v)<=len(files):return files[int(v)-1]
        p=Path(v.strip("'\"")).expanduser()
        if p.is_file():return p
        print(RD+' File not found.'+NC);pause()
# ============================================================================
# #MARKER: SERIES / SEASON DETAIL VIEWER
# ============================================================================
# Show episode-level data for a selected recognized series, grouped by
# season. Report each season's median known container runtime, codec
# distributions and per-file stream summary, with positive measured
# subtitle overruns marked where present. No media access is needed.
def series(rows):
    g=groups([x for x in rows if not x['Error']])
    if not g:print(' No numbered episodes found.'); pause();return
    names=sorted(g)
    while True:
        idx=menu('SERIES  /  SEASON DETAILS',names)
        if not idx:return
        name=names[idx-1]
        lines=[header(name.upper())]
        for k,l in sorted(g[name].items()):
            d=[seconds(x['Duration_seconds']) for x in l]
            d=[n for n in d if n is not None]
            lines+=['',CY+f'  S{k:02}   {len(l)} files   Median runtime '+clock(median(d) if d else None)+NC]
            lines+=wrapped(mix(tally(l,video))+'  |  '+mix(tally(l,lambda x:audio(x)+channels(x))))
            for x in sorted(l,key=lambda x:x['File']):
                mark=f"   Subtitle +{overrun(x):.3f}s" if overrun(x) else ''
                lines+=wrapped(clock(seconds(x['Duration_seconds'])).rjust(7)+'  '+Path(x['File']).stem+'   '+video(x)+' / '+audio(x)+channels(x)+mark)
        view('\n'.join(lines))
# ============================================================================
# #MARKER: BEFORE / AFTER AUDIT COMPARISON
# ============================================================================
# Compare two saved inventories by exact recorded relative path. Reject
# duplicate paths because they would make matching ambiguous. Report
# additions, removals, and matched records whose duration or stored
# metadata differs. A rename appears as a removed and added path.
#
# Subtitle-overrun track details are compared only when both records
# have complete timing checks. Duration changes here refer to container
# duration, not necessarily a change in picture or audio content.
def compare(old,new):
    a,b=({x['File']:x for x in rows} for rows in (old,new))
    if len(a)!=len(old) or len(b)!=len(new):raise ValueError('Duplicate paths prevent a reliable comparison.')
    lines=[header('EARLIER AUDIT  -->  CURRENT AUDIT')]
    lines+=wrapped(f'Added {len(b.keys()-a.keys())}   Removed {len(a.keys()-b.keys())}   Matched {len(a.keys()&b.keys())}')
    for x in sorted(a.keys()^b.keys()):lines+=wrapped(('Added    ' if x in b else 'Removed  ')+x)
    count=0
    for x in sorted(a.keys()&b.keys()):
        changes=[k for k in FIELDS[1:] if k!='Duration_seconds' and a[x][k]!=b[x][k]]
        d,e=[seconds(y[x]['Duration_seconds']) for y in (a,b)]
        if a[x]['Timing_status']==b[x]['Timing_status']=='Checked' and a[x]['Overrun_tracks']!=b[x]['Overrun_tracks']:
            changes.append('Subtitle overrun')
        if d==e and not changes:continue
        count+=1
        lines+=['']+wrapped(x)
        delta=f'  ({e-d:+.2f}s)' if e and d else ''
        lines+=['    '+YE+clock(d)+NC+CY+' --> '+NC+GR+clock(e)+NC+delta]
        if changes:lines+=wrapped('Changed fields   '+', '.join(changes))
    lines+=['',f'  Changed records   {count}']
    return '\n'.join(lines)
# ============================================================================
# #MARKER: INTERACTIVE AUDIT VIEWER / SEARCH AND DIAGNOSTICS
# ============================================================================
# Load the selected report once and display its collection summary.
# In an interactive terminal, the viewer gives access to series
# details, text search, probe failures/missing or incomplete evidence,
# comparison with an earlier audit, and detailed subtitle findings.
# Without a TTY, output the summary and return without opening a menu.
def viewer(path):
    rows=load(path)
    report=summary(path,rows)
    view(report)
    if not TTY:return
    while True:
        choice=menu('CODESCAN  /  AUDIT VIEWER',['Collection Report','Series / Season Details','Find Files And Inspect Streams','Probe Errors And Missing Data','Compare With Earlier Audit','Subtitle Overruns'],note=path.name)
        if choice==0:return
        if choice==1:view(report)
        if choice==2:series(rows)
        # Search all stored fields, or filter for missing/failed metadata
        # and incomplete packet timing, then present matching records.
        if choice in (3,4):
            query=ask('Search path or stream text | ENTER returns').casefold() if choice==3 else ''
            if choice==3 and not query:continue
            lines=[]; count=0
            for x in rows:
                if choice==3:
                    if query not in ' '.join(x.values()).casefold():continue
                elif not (x['Error'] or x['Timing_status']=='Incomplete' or not x['Video'] or not x['Audio'] or seconds(x['Duration_seconds']) is None):continue
                count+=1
                lines+=['']+wrapped(x['File'])+['    Runtime   '+clock(seconds(x['Duration_seconds']))]
                for k in ('Video','Audio','Subtitles','Error'):
                    if k=='Error' and not x[k]:continue
                    lines+=wrapped(k.ljust(10)+(x[k] or 'None recorded'),'    ')
                lines+=timing_lines(x)
            view('\n'.join([header(f'{count} MATCHING FILES')]+lines))
        if choice==6:view('\n'.join([header('SUBTITLE OVERRUNS')]+timing_report(rows,True)))
        if choice==5:
            try:
                earlier=pick()
                if earlier:view(compare(load(earlier),rows))
            except (OSError,ValueError,csv.Error) as e: print(RD+safe(e)+NC);pause()

# ============================================================================
# #MARKER: MAIN ENTRY POINT / COMMAND-LINE AND MENU ROUTING
# ============================================================================
# With a TSV argument, open it directly; --summary prints once without
# the viewer. Without an argument, the interactive main menu offers
# current-folder scan, recursive scan, or opening a saved report.
# Reject non-interactive menu use instead of waiting for input.
#
# Scan and viewer errors return through the existing error/message paths.
# Preserve the main routing and the exact end-of-heredoc delimiter below.
def main():
    parser=argparse.ArgumentParser(description='CodeScan 1.1 | Open the menu, or read a saved audit without rescanning.')
    parser.add_argument('audit',nargs='?',type=Path,help='CodeScan TSV to display')
    parser.add_argument('--summary',action='store_true',help='print once without the viewer menu')
    args=parser.parse_args()
    if args.audit:
        if args.summary:print(summary(args.audit,load(args.audit)))
        else:viewer(args.audit)
        return
    if args.summary or not TTY:parser.error('Supply a TSV path or run interactively in a terminal.')
    while True:
        choice=menu('CODESCAN  /  MEDIA INSPECTION',['Scan Current Folder','Scan Current Folder Recursively','Open Saved TSV Audit'],'Exit',str(ROOT))
        if not choice:return
        try:
            path=pick() if choice==3 else scan(choice==2)
            if path:viewer(path)
        except (OSError,ValueError,csv.Error) as e:print(RD+safe(e)+NC);pause()
        except KeyboardInterrupt:print(YE+'\n Cancelled.'+NC);pause()
# Top-level termination handling: user cancellation, closed output pipes,
# and expected file/TSV errors retain their existing exit behavior.
try:main()
except (KeyboardInterrupt,EOFError):print(NC);sys.exit(130)
except BrokenPipeError:sys.exit(0)
except (OSError,ValueError,csv.Error) as e:sys.exit(safe(e))
PYTHON

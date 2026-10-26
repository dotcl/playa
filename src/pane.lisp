;;;; pane.lisp — pane = one playback surface. VideoView + MediaPlayer + playlist + dedicated transport.
;;;;
;;;; Layout: outer Border (selection highlight & leaf of the split tree)
;;;;   └ inner DockPanel
;;;;        ├ strip (bottom: file name / ▶ / seek / time / volume. Shown only for the focused pane)
;;;;        └ content Grid (remaining: VideoView + placeholder stacked)
;;;; While empty, VideoView is hidden (no native surface appears, so an empty pane behaves as plain
;;;; Avalonia and passes clicks/drops through). During playback the video = native HWND, so clicks
;;;; do not reach Avalonia; on Windows NativeVideoInput subclasses the libvlc video window to pick up
;;;; left = select / right = menu.
(in-package :playa)

(defstruct pane
  container inner content video-view media-player placeholder
  ;; Dedicated transport
  strip play-btn seek seek-fill time-label vol vol-fill
  (volume 100)         ; Volume 0-100 (custom bar. slider removed)
  (seeking nil)
  (mix-id -1)          ; Windows: source id of Playa.Mixer (for per-pane volume)
  (compress nil)       ; Windows: even out loudness through the mixer's compressor (C)
  (denoise nil)        ; Windows: background-noise filter, nil / :lowcut / :rnnoise (Shift+C cycles)
  comp-box comp-label comp-in comp-out   ; its meter in the bar: gain readout + in/out level bars
  (comp-in-db -96.0) (comp-out-db -96.0) ; meter levels as drawn (they fall slowly, like a VU)
  menu                 ; right-click menu (opened on border for empty pane, via native hook during playback)
  left-cb right-cb     ; delegates for native hook (created once and reused)
  (repeat :off)        ; :off / :all / :one
  (shuffle nil)
  (rate 1.0)           ; playback speed multiplier (1.0 = normal). Reapplied on tick / new track.
  mute-vol             ; volume before mute (for restoring per-pane mute)
  pending-seek         ; for post-end seek: target ms to apply once playback restarts and reaches Playing
  ab-a ab-b            ; A point / B point (ms) of A-B Repeat. Loops when both are non-nil
  scene-start          ; range-scene marking in progress: start ms (nil = not marking)
  resume-ms            ; resume position on session restore (applied on first ▶, one-shot)
  (playlist nil) (index 0) source
  (pl-cursor 0)        ; cursor row when Playlist is focused (per pane)
  (recent-cursor 0))   ; cursor row when Recent is focused (per pane)

(defun %macos-libvlc-dir ()
  "Directory holding libvlc.dylib on macOS, searched in priority order, or nil.
   1. bundled next to the executable (Contents/MacOS/lib — populated by `make app`)
   2. Homebrew's libvlc
   3. an installed VLC.app
   The NuGet VideoLAN.LibVLC.Mac package only ships an obsolete x86_64 dylib, so on Apple
   Silicon LibVLCSharp cannot find a usable libvlc on its own — we point Core.Initialize at one."
  (let* ((base (ignore-errors (dotnet:static "System.AppContext" "BaseDirectory")))
         (cands (remove nil
                        (list (and base (concatenate 'string base "lib"))
                              "/opt/homebrew/lib"
                              "/usr/local/lib"
                              "/Applications/VLC.app/Contents/MacOS/lib"))))
    (find-if (lambda (d) (%file-exists (concatenate 'string d "/libvlc.dylib"))) cands)))

(defun %macos-vlc-plugin-dir (libdir)
  "The plugins directory for a given libvlc lib dir, or nil. Homebrew uses <lib>/vlc/plugins;
   VLC.app and a bundled copy use <lib>/../plugins."
  (find-if (lambda (d) (and d (%dir-exists d)))
           (list (concatenate 'string libdir "/vlc/plugins")
                 (concatenate 'string libdir "/../plugins")
                 (concatenate 'string libdir "/plugins"))))

(defun %ensure-libvlc ()
  "Lazily create and return the single LibVLC.
   --no-keyboard-events / --no-mouse-events stop libvlc's X11 video window from selecting
   input events; otherwise the vout swallows keyboard input and the Avalonia window's
   KeyDown handler never fires while a video plays (vi-keys die). Mouse is handled by our
   own native hook, so libvlc doesn't need those events either."
  (or *libvlc*
      (progn
        ;; macOS: hand Core.Initialize an explicit libvlc directory (see %macos-libvlc-dir), and
        ;; point VLC_PLUGIN_PATH at the matching plugins dir so libvlc finds its codecs without any
        ;; external env setup. Other OSes (and macOS when nothing is found) use LibVLCSharp's search.
        (let ((dir (and (%macos-p) (%macos-libvlc-dir))))
          (when (and *debug* dir) (log-err "libvlc" (format nil "dir=~a plug=~a" dir (%macos-vlc-plugin-dir dir))))
          (if dir
              (let ((plug (%macos-vlc-plugin-dir dir)))
                (when plug
                  ;; Must use libc setenv (not .NET SetEnvironmentVariable): libvlc reads the C
                  ;; runtime's environ via getenv, which .NET's managed copy never reaches.
                  (ignore-errors
                    (dotnet:static "Playa.NativeVideoInputMac" "SetEnv" "VLC_PLUGIN_PATH" plug)))
                (dotnet:static "LibVLCSharp.Shared.Core" "Initialize" dir))
              (dotnet:static "LibVLCSharp.Shared.Core" "Initialize")))
        (setf *libvlc* (dotnet:new "LibVLCSharp.Shared.LibVLC"
                                   #("--no-keyboard-events" "--no-mouse-events"))))))

(defun %libvlc-version ()
  "Version string of the native libvlc engine (e.g. \"3.0.18 Vetinari\"), or nil if unavailable.
   Ensures libvlc is loaded first, so it works even before any media plays."
  (ignore-errors (dotnet:invoke (%ensure-libvlc) "get_Version")))

(defun %mp-add-end (mp thunk)
  "Subscribe thunk to MediaPlayer's EndReached (called from the VLC thread, so %ui-post is required inside thunk)."
  (handler-case
      (dotnet:invoke mp "add_EndReached"
                     (dotnet:make-delegate
                      "System.EventHandler`1[[System.EventArgs, System.Private.CoreLib]]"
                      (lambda (s e) (declare (ignore s e)) (funcall thunk))))
    (error (e) (log-err "mp-add-end" e))))

;;; --- Dedicated transport (one per pane) --------------------------------
(defun %build-pane-transport (pane)
  "Bottom bar dedicated to PANE. [▶ | file name | …seek… | time | vol]."
  (let ((bar   (dotnet:new "Avalonia.Controls.DockPanel"))
        (play  (dotnet:new "Avalonia.Controls.Button"))
        (plbtn (dotnet:new "Avalonia.Controls.Button"))
        (seek  (dotnet:new "Avalonia.Controls.Grid"))     ; thin track
        (fill  (dotnet:new "Avalonia.Controls.Border"))   ; progress fill
        (tl    (dotnet:new "Avalonia.Controls.TextBlock"))
        (vol   (dotnet:new "Avalonia.Controls.Grid"))     ; volume track (thin)
        (vfill (dotnet:new "Avalonia.Controls.Border")))  ; volume fill
    (setf (pane-play-btn pane) play
          (pane-seek pane) seek (pane-seek-fill pane) fill (pane-time-label pane) tl
          (pane-vol pane) vol (pane-vol-fill pane) vfill)
    (dotnet:invoke bar "set_Background" (brush "DimGray"))
    (dotnet:invoke play "set_Content" "▶")
    (dotnet:invoke play "set_Width" 32d0)
    (dotnet:invoke play "set_Height" 22d0)
    (dotnet:invoke play "set_Padding" (dotnet:new "Avalonia.Thickness" 0d0))
    (dotnet:add-event play "Click" (lambda (s e) (declare (ignore s e)) (%pane-toggle pane)))
    ;; Toggle Playlist display.
    (dotnet:invoke plbtn "set_Content" "☰")
    (dotnet:invoke plbtn "set_Width" 30d0)
    (dotnet:invoke plbtn "set_Height" 22d0)
    (dotnet:invoke plbtn "set_Padding" (dotnet:new "Avalonia.Thickness" 0d0))
    (dotnet:add-event plbtn "Click" (lambda (s e) (declare (ignore s e)) (%toggle-playlist pane)))
    ;; thin seek track (5px tall, vertically centered) + progress fill. Click/drag to seek to position.
    (dotnet:invoke seek "set_Height" 5d0)
    (dotnet:invoke seek "set_VerticalAlignment" (valign "Center"))
    (let ((b (dotnet:new "Avalonia.Media.SolidColorBrush")))
      (dotnet:invoke b "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#555555"))
      (dotnet:invoke seek "set_Background" b))
    (dotnet:invoke fill "set_Background" (brush "DodgerBlue"))
    (dotnet:invoke fill "set_HorizontalAlignment" (halign "Left"))
    (dotnet:invoke fill "set_Width" 0d0)
    (dotnet:invoke (dotnet:invoke seek "get_Children") "Add" fill)
    (%add-pointer-handler seek "PointerPressedEvent" "Avalonia.Input.PointerPressedEventArgs"
                          (lambda (s e) (declare (ignore s))
                            (setf (pane-seeking pane) t) (%pane-seek-to-pointer pane seek e)))
    (%add-pointer-handler seek "PointerMovedEvent" "Avalonia.Input.PointerEventArgs"
                          (lambda (s e) (declare (ignore s))
                            (when (pane-seeking pane) (%pane-seek-to-pointer pane seek e))))
    (%add-pointer-handler seek "PointerReleasedEvent" "Avalonia.Input.PointerReleasedEventArgs"
                          (lambda (s e) (declare (ignore s e)) (setf (pane-seeking pane) nil)))
    (dotnet:invoke tl "set_Text" "0:00 / 0:00")
    (dotnet:invoke tl "set_FontSize" 11d0)
    (dotnet:invoke tl "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke tl "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke tl "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 0d0 6d0 0d0))
    ;; Volume is also a thin custom bar (width 70, height 5). Click/drag to set volume. Fill shows the volume value.
    (dotnet:invoke vol "set_Width" 70d0)
    (dotnet:invoke vol "set_Height" 5d0)
    (dotnet:invoke vol "set_VerticalAlignment" (valign "Center"))
    (let ((b (dotnet:new "Avalonia.Media.SolidColorBrush")))
      (dotnet:invoke b "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#555555"))
      (dotnet:invoke vol "set_Background" b))
    (dotnet:invoke vfill "set_Background" (brush "Gainsboro"))
    (dotnet:invoke vfill "set_HorizontalAlignment" (halign "Left"))
    (dotnet:invoke vfill "set_Width" 70d0)   ; default 100%
    (dotnet:invoke (dotnet:invoke vol "get_Children") "Add" vfill)
    (flet ((volset (e)
             (ignore-errors
               (let* ((px (dotnet:invoke (dotnet:invoke e "GetPosition" vol) "get_X"))
                      (w  (dotnet:invoke (dotnet:invoke vol "get_Bounds") "get_Width"))
                      (frac (if (> w 0) (max 0d0 (min 1d0 (/ px w))) 0d0)))
                 (setf (pane-volume pane) (round (* frac 100)))
                 (dotnet:invoke vfill "set_Width" (coerce (* frac w) 'double-float))
                 (%apply-pane-volume pane)))))
      (%add-pointer-handler vol "PointerPressedEvent" "Avalonia.Input.PointerPressedEventArgs"
                            (lambda (s e) (declare (ignore s)) (setf (pane-seeking pane) t) (volset e)))
      (%add-pointer-handler vol "PointerMovedEvent" "Avalonia.Input.PointerEventArgs"
                            (lambda (s e) (declare (ignore s)) (when (pane-seeking pane) (volset e))))
      (%add-pointer-handler vol "PointerReleasedEvent" "Avalonia.Input.PointerReleasedEventArgs"
                            (lambda (s e) (declare (ignore s e)) (setf (pane-seeking pane) nil))))
    ;; The file name is NOT in the bar (it pushed the seek track off-screen when long); it goes in
    ;; the window title instead (active pane's file — see %update-window-title).
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" play  (dotnet:static "Avalonia.Controls.Dock" "Left"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" plbtn (dotnet:static "Avalonia.Controls.Dock" "Left"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" vol   (dotnet:static "Avalonia.Controls.Dock" "Right"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" tl    (dotnet:static "Avalonia.Controls.Dock" "Right"))
    (let ((comp (%build-compressor-meter pane))
          (c (dotnet:invoke bar "get_Children")))
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" comp (dotnet:static "Avalonia.Controls.Dock" "Right"))
      (dotnet:invoke c "Add" play)
      (dotnet:invoke c "Add" plbtn)
      (dotnet:invoke c "Add" vol)
      (dotnet:invoke c "Add" tl)
      (dotnet:invoke c "Add" comp)    ; left of the time label; shown while the compressor is on
      (dotnet:invoke c "Add" seek))   ; last child = remaining width
    bar))

(defun %meter-track (fill-brush)
  "A thin level bar (60 x 3): (values track fill). The fill's width is set by %update-compressor-meter."
  (let ((track (dotnet:new "Avalonia.Controls.Grid"))
        (fill (dotnet:new "Avalonia.Controls.Border"))
        (bg (dotnet:new "Avalonia.Media.SolidColorBrush")))
    (dotnet:invoke bg "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#555555"))
    (dotnet:invoke track "set_Background" bg)
    (dotnet:invoke track "set_Width" 60d0)
    (dotnet:invoke track "set_Height" 3d0)
    (dotnet:invoke track "set_Margin" (dotnet:new "Avalonia.Thickness" 0d0 1d0 0d0 1d0))
    (dotnet:invoke fill "set_Background" fill-brush)
    (dotnet:invoke fill "set_HorizontalAlignment" (halign "Left"))
    (dotnet:invoke fill "set_Width" 0d0)
    (dotnet:invoke (dotnet:invoke track "get_Children") "Add" fill)
    (values track fill)))

(defun %build-compressor-meter (pane)
  "[NR−6 +10dB ▬▬▬ in / ▬▬▬ out]: what the denoiser and the compressor are doing right now.
Hidden while both are off."
  (let ((box (dotnet:new "Avalonia.Controls.StackPanel"))
        (bars (dotnet:new "Avalonia.Controls.StackPanel"))
        (lbl (dotnet:new "Avalonia.Controls.TextBlock")))
    (dotnet:invoke box "set_Orientation" (dotnet:static "Avalonia.Layout.Orientation" "Horizontal"))
    (dotnet:invoke box "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke box "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 0d0 0d0 0d0))
    (dotnet:invoke box "set_IsVisible" nil)
    (dotnet:invoke lbl "set_FontSize" 10d0)
    (dotnet:invoke lbl "set_Width" 72d0)
    (dotnet:invoke lbl "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke lbl "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke bars "set_VerticalAlignment" (valign "Center"))
    (multiple-value-bind (in-track in-fill) (%meter-track (brush "Gray"))
      (multiple-value-bind (out-track out-fill) (%meter-track (brush "Gainsboro"))
        (dotnet:invoke (dotnet:invoke bars "get_Children") "Add" in-track)
        (dotnet:invoke (dotnet:invoke bars "get_Children") "Add" out-track)
        (setf (pane-comp-in pane) in-fill (pane-comp-out pane) out-fill)))
    (dotnet:invoke (dotnet:invoke box "get_Children") "Add" lbl)
    (dotnet:invoke (dotnet:invoke box "get_Children") "Add" bars)
    (setf (pane-comp-box pane) box (pane-comp-label pane) lbl)
    box))

(defun %update-compressor-meter (pane)
  "Redraw PANE's meter from Playa.Mixer.Meter (every 100 ms while the compressor or the denoiser
is on). Levels map -48..0 dBFS onto the bar; drawn levels fall 1.5 dB per tick at most, like a VU.
The text: what the noise filter removed (LC = low cut, NR = RNNoise), then the gain the compressor
applies."
  (let* ((m (dotnet:static "Playa.Mixer" "Meter" (pane-mix-id pane)))
         (in (dotnet:invoke m "GetValue" 0))
         (out (dotnet:invoke m "GetValue" 1))
         (gain (dotnet:invoke m "GetValue" 2))
         (nr (dotnet:invoke m "GetValue" 3)))
    (setf (pane-comp-in-db pane) (max in (- (pane-comp-in-db pane) 1.5))
          (pane-comp-out-db pane) (max out (- (pane-comp-out-db pane) 1.5)))
    (flet ((width (db) (coerce (* 60 (max 0 (min 1 (/ (+ db 48) 48)))) 'double-float)))
      (dotnet:invoke (pane-comp-in pane) "set_Width" (width (pane-comp-in-db pane)))
      (dotnet:invoke (pane-comp-out pane) "set_Width" (width (pane-comp-out-db pane))))
    (flet ((signed (x) (format nil "~:[−~;+~]~d" (>= x 0) (abs (round x)))))
      (dotnet:invoke (pane-comp-label pane) "set_Text"
                     (format nil "~@[~a~]~:[~; ~]~@[~adB~]~:[~;dB~]"
                             (and (pane-denoise pane)
                                  (format nil "~a~a" (if (eq (pane-denoise pane) :rnnoise) "NR" "LC") (signed nr)))
                             (and (pane-denoise pane) (pane-compress pane))
                             (and (pane-compress pane) (signed gain))
                             (and (pane-denoise pane) (not (pane-compress pane))))))
    (dotnet:invoke (pane-comp-label pane) "set_Foreground"
                   (brush (cond ((not (pane-compress pane)) "LightSkyBlue")
                                ((> gain 0.5) "LightGreen") ((< gain -0.5) "Orange") (t "Gainsboro"))))))

(defun %pane-toggle (pane)
  "Playing→Pause / Paused→resume / Stopped or not started→Play current track (apply resume position if any)."
  (let* ((mp (pane-media-player pane))
         (st (ignore-errors (dotnet:invoke (dotnet:invoke mp "get_State") "ToString"))))
    (cond
      ((equal st "Playing") (ignore-errors (dotnet:invoke mp "SetPause" t)))
      ((equal st "Paused")  (ignore-errors (dotnet:invoke mp "SetPause" nil)))
      (t (when (pane-playlist pane)
           (let ((rt (pane-resume-ms pane)))
             (pane-play pane (nth (pane-index pane) (pane-playlist pane)))
             (when (and rt (> rt 1000)) (setf (pane-pending-seek pane) rt))
             (setf (pane-resume-ms pane) nil)))))))

(defun %apply-pane-volume (pane)
  "Apply the pane volume slider (0 while all-muted) to mp. Windows = mixer gain / others = native."
  (ignore-errors
    (let* ((slv (or (pane-volume pane) 100))
           (v   (if *all-muted* 0 slv))
           (mp  (pane-media-player pane)))
      (if (and (%windows-p) (>= (pane-mix-id pane) 0))
          (dotnet:static "Playa.Mixer" "SetGain" (pane-mix-id pane) (coerce (/ v 100d0) 'single-float))
          (progn (dotnet:invoke mp "set_Volume" v)
                 (dotnet:invoke mp "set_Mute" (if (<= v 0) t nil)))))))

(defun %marquee-literal (text)
  "TEXT as literal marquee text. libvlc expands the marquee through strftime (%Y...) and its own
$-sequences ($t = title...); a stray % ends up in the C runtime, which kills the process on a bad
conversion (\"25% original\" -> \"% o\": FAST_FAIL_INVALID_ARG in ucrtbase, the video freezes
first). Doubling both makes them plain characters."
  (with-output-to-string (o)
    (loop for c across text
          do (when (member c '(#\% #\$)) (write-char c o))
             (write-char c o))))

(defun %pane-osd (pane text &optional (ms 1800))
  "Burn a message onto the video as an OSD (libvlc marquee). Visible even in fullscreen.
Not shown for audio-only (no video). TEXT is shown as is (see %marquee-literal)."
  (ignore-errors
    (let ((mp (pane-media-player pane)))
      (flet ((mi (opt v) (dotnet:invoke mp "SetMarqueeInt"
                                        (dotnet:static "LibVLCSharp.Shared.VideoMarqueeOption" opt) v)))
        (mi "Enable" 1) (mi "Size" 28) (mi "Position" 4) (mi "Timeout" ms)
        (dotnet:invoke mp "SetMarqueeString"
                       (dotnet:static "LibVLCSharp.Shared.VideoMarqueeOption" "Text")
                       (%marquee-literal text))))))

(defun %pane-seek-ms (pane ms)
  "Seek to ms. If libvlc cannot seek due to Ended/Stopped etc., replay the current track and apply
once it reaches Playing (the tick processes pending-seek)."
  (ignore-errors
    (let* ((mp (pane-media-player pane))
           (st (dotnet:invoke (dotnet:invoke mp "get_State") "ToString")))
      (if (or (string= st "Ended") (string= st "Stopped") (string= st "NothingSpecial"))
          (let ((p (or (pane-source pane)
                       (and (pane-playlist pane) (nth (pane-index pane) (pane-playlist pane))))))
            (when p
              (setf (pane-pending-seek pane) (max 0 ms))
              (pane-play pane p)))
          (dotnet:invoke mp "set_Time" (max 0 ms))))))

(defun %pane-seek-rel (pane secs)
  "Seek secs seconds (±) from the current position. Clamped within the duration."
  (ignore-errors
    (let* ((mp (pane-media-player pane))
           (tnow (dotnet:invoke mp "get_Time"))
           (len  (dotnet:invoke mp "get_Length")))
      (when (and tnow (>= tnow 0))
        (let ((ms (+ tnow (* secs 1000))))
          (when (and len (> len 0)) (setf ms (min ms (- len 1))))
         (%pane-seek-ms pane (max 0 ms))))))) 

(defun %pane-goto (pane n)
  "Interpret number n as MMSS (rightmost 2 digits = seconds / next 2 = minutes / above = hours) and seek absolutely. e.g. 3230→32:30.
Ignore (cancel) specifications beyond the duration (libvlc becomes unstable if exceeded)."
  (ignore-errors
    (let* ((mp (pane-media-player pane))
           (sec (mod n 100)) (mn (mod (floor n 100) 100)) (hr (floor n 10000))
           (ms (* (+ sec (* mn 60) (* hr 3600)) 1000))
           (len (dotnet:invoke mp "get_Length")))
      (when (and len (> len 0) (<= ms len))    ; seek only when within the duration
        (%pane-seek-ms pane ms)))))

(defun %pane-vol-set (pane v)
  "Set volume to v (0-100)."
  (ignore-errors
    (let ((nv (max 0 (min 100 (round v)))))
      (setf (pane-volume pane) nv)
      (%apply-pane-volume pane)
      (let ((w (dotnet:invoke (dotnet:invoke (pane-vol pane) "get_Bounds") "get_Width")))
        (dotnet:invoke (pane-vol-fill pane) "set_Width" (coerce (* (/ nv 100d0) w) 'double-float)))
      (%pane-osd pane (format nil "Volume ~d" nv) 1200))))

(defun %pane-vol-rel (pane delta)
  "Adjust volume by delta (±). Clamped to 0-100."
  (ignore-errors
    (let ((nv (max 0 (min 100 (+ (or (pane-volume pane) 100) delta)))))
      (setf (pane-volume pane) nv)
      (%apply-pane-volume pane)
      (ignore-errors
        (let ((w (dotnet:invoke (dotnet:invoke (pane-vol pane) "get_Bounds") "get_Width")))
          (dotnet:invoke (pane-vol-fill pane) "set_Width" (coerce (* (/ nv 100d0) w) 'double-float))))
      (%pane-osd pane (format nil "Volume ~d" nv) 1200))))

(defun %apply-pane-rate (pane)
  "Push the pane's stored playback rate to its MediaPlayer (idempotent; also called each tick so it
   survives a track change, which resets libvlc's rate to 1.0)."
  (ignore-errors
    (dotnet:invoke (pane-media-player pane) "SetRate" (coerce (pane-rate pane) 'single-float))))

(defun %pane-rate-rel (pane steps)
  "Change playback speed by steps×10% (clamped 0.25–4.0). Persisted on the pane and shown as OSD."
  (let ((nr (max 0.25 (min 4.0 (+ (pane-rate pane) (* steps 0.1))))))
    ;; snap to the nearest 0.1 so repeated ±10% stays on clean values (…0.9, 1.0, 1.1…).
    (setf (pane-rate pane) (/ (fround (* nr 10)) 10))
    (%apply-pane-rate pane)
    (%pane-osd pane (format nil "Speed ~,2fx" (pane-rate pane)) 1200)))

(defun %pane-rate-set (pane percent)
  "Set playback speed to PERCENT% (e.g. 100 = normal, 50 = half, 200 = double). Clamped 25–400.
   Bound to a numeric-prefixed D (100 D resets to normal), so no separate reset key is needed."
  (setf (pane-rate pane) (/ (max 25 (min 400 percent)) 100.0))
  (%apply-pane-rate pane)
  (%pane-osd pane (format nil "Speed ~,2fx" (pane-rate pane)) 1200))

(defun %pane-ab-cycle (pane)
  "Cycle A-B Repeat with one key: unset→A, A only→B (update A if before A), both→clear."
  (let ((tm (ignore-errors (dotnet:invoke (pane-media-player pane) "get_Time"))))
    (when (and tm (>= tm 0))
      (cond
        ((null (pane-ab-a pane)) (setf (pane-ab-a pane) tm (pane-ab-b pane) nil)
         (%pane-osd pane (format nil "Point A ~a" (%fmt-ms tm))))
        ((null (pane-ab-b pane))
         (if (> tm (pane-ab-a pane))
             (progn (setf (pane-ab-b pane) tm)
                    (%pane-osd pane (format nil "A-B Loop ~a-~a" (%fmt-ms (pane-ab-a pane)) (%fmt-ms tm))))
             (progn (setf (pane-ab-a pane) tm)
                    (%pane-osd pane (format nil "Point A ~a" (%fmt-ms tm))))))
        (t (setf (pane-ab-a pane) nil (pane-ab-b pane) nil)
           (%pane-osd pane "A-B cleared"))))))

(defun %show-audio-meter (pane)
  "The meter is shown while the compressor or the denoiser is on."
  (ignore-errors (dotnet:invoke (pane-comp-box pane) "set_IsVisible"
                                (and (or (pane-compress pane) (pane-denoise pane)) t))))

(defun %pane-denoise-toggle (pane)
  "Cycle this pane's background-noise filter: off -> low cut (120 Hz high-pass: car / air
   conditioning rumble) -> RNNoise (speech kept, the rest cut, 25% of the original mixed back) -> off.
   Windows only; RNNoise is skipped where rnnoise.dll does not load (only a win-arm64 build exists)
   or the device does not run at 48 kHz."
  (if (not (and (%windows-p) (>= (pane-mix-id pane) 0)))
      (%pane-osd pane "Noise filter: Windows only" 1200)
      (let ((next (case (pane-denoise pane)
                    ((nil) :lowcut)
                    (:lowcut (and (dotnet:static "Playa.Mixer" "DenoiseAvailable") :rnnoise))
                    (t nil))))
        (setf (pane-denoise pane) next)
        (dotnet:static "Playa.Mixer" "SetDenoise" (pane-mix-id pane)
                       (case next (:lowcut 1) (:rnnoise 2) (t 0)))
        (%show-audio-meter pane)
        (%pane-osd pane (case next
                          (:lowcut "Noise filter: low cut (below 120 Hz)")
                          (:rnnoise "Noise filter: RNNoise (25% original)")
                          (t "Noise filter OFF"))
                   1500))))

(defun %pane-compress-toggle (pane)
  "Even out this pane's loudness (Playa.Mixer's compressor: quiet speech up, shouting down).
   Windows only: elsewhere libvlc plays to the system directly, not through the mixer."
  (cond ((not (and (%windows-p) (>= (pane-mix-id pane) 0)))
         (%pane-osd pane "Compressor: Windows only" 1200))
        (t (setf (pane-compress pane) (not (pane-compress pane)))
           (dotnet:static "Playa.Mixer" "SetCompress" (pane-mix-id pane) (and (pane-compress pane) t))
           (%show-audio-meter pane)
           (%pane-osd pane (if (pane-compress pane) "Compressor ON" "Compressor OFF") 1200))))

(defun %pane-mute-toggle (pane)
  "Mute/unmute this pane only (toggle between volume 0 and the previous value)."
  (let ((cur (or (pane-volume pane) 100)))
    (if (> cur 0)
        (progn (setf (pane-mute-vol pane) cur (pane-volume pane) 0))
        (setf (pane-volume pane) (or (pane-mute-vol pane) 100)))
    (%apply-pane-volume pane)
    (ignore-errors
      (let ((w (dotnet:invoke (dotnet:invoke (pane-vol pane) "get_Bounds") "get_Width")))
        (dotnet:invoke (pane-vol-fill pane) "set_Width"
                       (coerce (* (/ (pane-volume pane) 100d0) w) 'double-float))))
    (%pane-osd pane (if (> (pane-volume pane) 0) (format nil "Volume ~d" (pane-volume pane)) "Mute") 1000)))

(defun %pane-seek-to-pointer (pane seek e)
  "Set the playback position from the PointerReleased position (pointer X within the seek slider ÷ width)."
  (ignore-errors
    (let* ((p (dotnet:invoke e "GetPosition" seek))
           (x (dotnet:invoke p "get_X"))
           (w (dotnet:invoke (dotnet:invoke seek "get_Bounds") "get_Width"))
           (frac (if (> w 0) (max 0d0 (min 1d0 (/ x w))) 0d0))
           (len (dotnet:invoke (pane-media-player pane) "get_Length")))
      ;; drag-follow: update fill width immediately.
      (ignore-errors (dotnet:invoke (pane-seek-fill pane) "set_Width" (coerce (* frac w) 'double-float)))
      (if (and len (> len 0))
          (%pane-seek-ms pane (round (* frac len)))   ; replay and seek even after end
          (dotnet:invoke (pane-media-player pane) "set_Position" (coerce frac 'single-float))))))

(defun %pane-tick (pane)
  "Reflect PANE state onto its own bar + per-pane volume + maintaining the native mouse hook."
  (let* ((mp  (pane-media-player pane))
         (len (ignore-errors (dotnet:invoke mp "get_Length")))
         (tm  (ignore-errors (dotnet:invoke mp "get_Time")))
         (playing (ignore-errors (dotnet:invoke mp "get_IsPlaying"))))
    (ignore-errors (dotnet:invoke (pane-play-btn pane) "set_Content" (if playing "⏸" "▶")))
    ;; A-B Repeat: jump back to A on reaching B.
    (when (and playing (pane-ab-a pane) (pane-ab-b pane) tm (>= tm (pane-ab-b pane)))
      (ignore-errors (dotnet:invoke mp "set_Time" (pane-ab-a pane))))
    (when (and len (> len 0))
      (unless (pane-seeking pane)
        (ignore-errors
          (let ((w (dotnet:invoke (dotnet:invoke (pane-seek pane) "get_Bounds") "get_Width")))
            (dotnet:invoke (pane-seek-fill pane) "set_Width"
                           (* (coerce w 'double-float)
                              (max 0d0 (min 1d0 (/ (coerce (or tm 0) 'double-float) len))))))))
      (ignore-errors
        (dotnet:invoke (pane-time-label pane) "set_Text"
                       (format nil "~a / ~a~@[ ~a~]" (%fmt-ms tm) (%fmt-ms len)
                               (and (pane-ab-a pane) (pane-ab-b pane) "A⟲B")))))
    ;; pending post-end seek: replay, and once Playing jump to the target position.
    (when (and (pane-pending-seek pane) playing)
      (ignore-errors (dotnet:invoke mp "set_Time" (pane-pending-seek pane)))
      (setf (pane-pending-seek pane) nil))
    ;; per-pane volume (0 while all-muted).
    (%apply-pane-volume pane)
    ;; per-pane playback speed (libvlc resets rate to 1.0 on a new track, so reassert non-default).
    (when (and playing (/= (pane-rate pane) 1.0)) (%apply-pane-rate pane))
    ;; sync the volume fill with the volume value.
    (ignore-errors
      (let ((w (dotnet:invoke (dotnet:invoke (pane-vol pane) "get_Bounds") "get_Width")))
        (dotnet:invoke (pane-vol-fill pane) "set_Width"
                       (coerce (* (/ (or (pane-volume pane) 100) 100d0) w) 'double-float))))
    ;; Hook mouse input of the libvlc video window (idempotent — re-hooks on window recreation).
    ;; Windows/Linux only: the native video surface swallows Avalonia pointer events there. On macOS
    ;; Avalonia raises PointerPressed/ContextRequested even over the libvlc NSView, so clicks are
    ;; handled by the pane's own Avalonia handlers and no native hook is needed.
    (when (pane-left-cb pane)
      (cond
        ((%windows-p)
         (ignore-errors
           (dotnet:static "Playa.NativeVideoInput" "Ensure"
                          (dotnet:invoke mp "get_Hwnd") (pane-left-cb pane) (pane-right-cb pane))))
        ((%linux-x11-p)
         (ignore-errors
           (dotnet:static "Playa.NativeVideoInputLinux" "Ensure"
                          (dotnet:invoke mp "get_XWindow") (pane-left-cb pane) (pane-right-cb pane))))))))

;;; --- right-click menu (MenuFlyout: can be shown programmatically via ShowAt) ----------
(defun %build-pane-menu (pane)
  "Menu for a pane (MenuFlyout). Each item first selects this pane, then acts."
  (let ((menu (dotnet:new "Avalonia.Controls.MenuFlyout")))
    (flet ((sel () (setf *selected-pane* pane) (%apply-selection))
           (add (label fn)
             (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
               (dotnet:invoke it "set_Header" label)
               (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e))
                                              (handler-case (funcall fn) (error (er) (log-err "menu" er)))))
               (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" it)))
           (sep ()
             (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" (dotnet:new "Avalonia.Controls.Separator"))))
      (add "Play / Pause" (lambda () (sel) (%pane-toggle pane)))
      (add "Show/Hide Playlist" (lambda () (sel) (%toggle-playlist pane)))
      (add "Compressor on/off" (lambda () (sel) (%pane-compress-toggle pane)))
      (add "Noise filter: off / low cut / RNNoise" (lambda () (sel) (%pane-denoise-toggle pane)))
      (sep)
      (add "Split left/right" (lambda () (sel) (cmd-split-right)))
      (add "Split top/bottom" (lambda () (sel) (cmd-split-down)))
      (add "Close this pane" (lambda () (sel) (cmd-close-pane)))
      (sep)
      (add "Stop all / Resume" (lambda () (%toggle-pause-all)))
      (add "Mute all / Unmute" (lambda () (%toggle-mute-all))))
    menu))

(defun %close-all-menus ()
  "Close all open pane menus (so multiple do not appear at once)."
  (dolist (pn *panes*)
    (ignore-errors (dotnet:invoke (pane-menu pn) "Hide"))))

(defun %popup-pane-menu-avalonia (pane target)
  "For an empty pane (plain Avalonia): open directly at Avalonia's pointer position."
  (handler-case
      (progn (%close-all-menus)
             (dotnet:invoke (pane-menu pane) "ShowAt" target t))
    (error (e) (log-err "popup" e))))

(defun %popup-pane-menu (pane)
  "For native video clicks (Windows/Linux): Avalonia does not know the pointer position, so convert
the cursor screen coordinates recorded by the native hook into Window client coordinates and open at
a Window-based offset. macOS uses Avalonia's ContextRequested -> %popup-pane-menu-avalonia instead."
  (handler-case
      (let* ((vv    (pane-video-view pane))
             (menu  (pane-menu pane))
             (tl    (dotnet:static "Avalonia.Controls.TopLevel" "GetTopLevel" vv))
             (scale (dotnet:invoke tl "get_RenderScaling"))   ; for physical px→DIP conversion
             ;; "physical px offset from the top-left of the video window" recorded by the native hook.
             (ni-cls (if (%windows-p) "Playa.NativeVideoInput" "Playa.NativeVideoInputLinux"))
             (lx (dotnet:static ni-cls "LastX"))
             (ly (dotnet:static ni-cls "LastY")))
        (%close-all-menus)
        (dotnet:invoke menu "set_Placement" (dotnet:static "Avalonia.Controls.PlacementMode" "TopEdgeAlignedLeft"))
        (dotnet:invoke menu "set_HorizontalOffset" (coerce (/ lx scale) 'double-float))
        (dotnet:invoke menu "set_VerticalOffset"   (coerce (/ ly scale) 'double-float))
        (dotnet:invoke menu "ShowAt" vv))   ; relative to VideoView top-left (= video window top-left)
    (error (e) (log-err "popup" e))))

;;; --- asynchronous fetch of track length (Duration) -------------------------------
(defun %track-dur-str (pane path)
  "Length string for path (cache only. Parsing is kicked off in bulk by %kick-durations when the panel is shown)."
  (declare (ignore pane))
  (let ((ms (gethash path *dur-cache*)))
    (if ms (%fmt-ms ms) "--:--")))

(defun %kick-durations (pane)
  "Asynchronously parse the length of each Playlist track (only those not yet fetched). Call only when the panel is opened."
  (dolist (path (pane-playlist pane))
    (unless (gethash path *dur-cache*)
      (%kick-parse-duration pane path))))

(defun %kick-parse-duration (pane path)
  "Asynchronously parse Media and cache the length. Rebuild the row on completion. No duplicate requests."
  (unless (gethash path *dur-pending*)
    (setf (gethash path *dur-pending*) t)
    (handler-case
      (let ((m (dotnet:new "LibVLCSharp.Shared.Media" (%ensure-libvlc) path
                           (dotnet:static "LibVLCSharp.Shared.FromType" "FromPath") #())))
        (push m *dur-media*)
        (dotnet:invoke m "add_ParsedChanged"
          (dotnet:make-delegate
           "System.EventHandler`1[[LibVLCSharp.Shared.MediaParsedChangedEventArgs, LibVLCSharp]]"
           (lambda (s e) (declare (ignore s e))
             (ignore-errors (setf (gethash path *dur-cache*) (dotnet:invoke m "get_Duration")))
             (%ui-post (lambda () (%refresh-playlist pane))))))
        (dotnet:invoke m "Parse"
                       (dotnet:static "LibVLCSharp.Shared.MediaParseOptions" "ParseLocal") -1))
      (error (e) (log-err "kick-parse" e)))))

;;; --- pane creation ---------------------------------------------------------
(defun make-player-pane ()
  (let* ((mp      (dotnet:new "LibVLCSharp.Shared.MediaPlayer" (%ensure-libvlc)))
         (vv      (dotnet:new "LibVLCSharp.Avalonia.VideoView"))
         (ph      (dotnet:new "Avalonia.Controls.TextBlock"))
         (content (dotnet:new "Avalonia.Controls.Grid"))
         (inner   (dotnet:new "Avalonia.Controls.DockPanel"))
         (border  (dotnet:new "Avalonia.Controls.Border"))
         (pane    (make-pane :container border :inner inner :content content
                             :video-view vv :media-player mp :placeholder ph)))
    (dotnet:invoke vv "set_MediaPlayer" mp)
    (dotnet:invoke vv "set_IsVisible" nil)
    ;; Keep the native video surface out of the keyboard-focus chain (hygiene). Note this is
    ;; not sufficient on Linux: even with focus on a managed element, Avalonia does not raise
    ;; KeyDown while the libvlc surface is present, so keys are captured via the native XI2
    ;; hook instead (NativeVideoInputLinux + %native-key).
    (ignore-errors (dotnet:invoke vv "set_Focusable" nil))
    (dotnet:invoke ph "set_Text" "Drop video/audio files here")
    (dotnet:invoke ph "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke ph "set_HorizontalAlignment" (halign "Center"))
    (dotnet:invoke ph "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke content "set_Background" (brush "Black"))
    (let ((kids (dotnet:invoke content "get_Children")))
      (dotnet:invoke kids "Add" vv)
      (dotnet:invoke kids "Add" ph))
    ;; inner DockPanel = [strip (bottom) | content (remaining)].
    ;; The Playlist / Recent panels are now single shared controls at the window level (not per pane).
    (let ((strip (%build-pane-transport pane)))
      (setf (pane-strip pane) strip)
      (dotnet:invoke strip "set_IsVisible" nil)
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" strip (dotnet:static "Avalonia.Controls.Dock" "Bottom"))
      (let ((ic (dotnet:invoke inner "get_Children")))
        (dotnet:invoke ic "Add" strip)     ; bottom
        (dotnet:invoke ic "Add" content)))  ; remaining
    (dotnet:invoke border "set_Child" inner)
    (dotnet:invoke border "set_BorderThickness" (thickness 2))
    (dotnet:invoke border "set_BorderBrush" (brush "Transparent"))
    ;; Menu (MenuFlyout). Empty pane opens via the border's ContextRequested; during playback via the native hook.
    (setf (pane-menu pane) (%build-pane-menu pane))
    (dotnet:add-event border "ContextRequested"
                      (lambda (s e) (declare (ignore s e))
                        (setf *selected-pane* pane) (%apply-selection)
                        (%popup-pane-menu-avalonia pane (pane-container pane))))
    ;; Left-click selects the pane. Tunnel + handledEventsToo so it fires even over the libvlc
    ;; video surface (a plain bubbling PointerPressed on the border never sees clicks the native
    ;; video control consumes). On macOS this replaces the CGEventTap left-click path entirely.
    (%add-pointer-handler border "PointerPressedEvent" "Avalonia.Input.PointerPressedEventArgs"
                          (lambda (s e) (declare (ignore s e))
                            (setf *selected-pane* pane) (%apply-selection)))
    ;; macOS: pane-swap drag via Avalonia pointer events (Win/Linux use the native hook instead).
    (when (%macos-p) (%setup-macos-pane-drag pane border))
    ;; delegates for the native hook (created once. callbacks go to the UI thread).
    (setf (pane-left-cb pane)
          (dotnet:make-delegate "System.Action"
            (lambda () (%ui-post (lambda () (%close-all-menus)
                                   (setf *selected-pane* pane) (%apply-selection)))))
          (pane-right-cb pane)
          (dotnet:make-delegate "System.Action"
            (lambda () (%ui-post (lambda () (setf *selected-pane* pane) (%apply-selection)
                                   (%popup-pane-menu pane))))))
    (%mp-add-end mp (lambda () (%ui-post (lambda () (pane-advance pane)))))
    ;; Windows: route audio to the custom mixer (must register before Play).
    (when (%windows-p)
      (ignore-errors (setf (pane-mix-id pane) (dotnet:static "Playa.Mixer" "Register" mp))))
    (%pane-enable-drop pane)
    pane))

(defun %pane-enable-drop (pane)
  "Make the pane's Border a drop target. An empty pane is a plain Avalonia control, so drops pass through."
  (let ((c (pane-container pane)))
    (dotnet:static "Avalonia.Input.DragDrop" "SetAllowDrop" c t)
    (%dnd-add-handler c "DragOverEvent"
                      (lambda (s e) (declare (ignore s))
                        (setf *selected-pane* pane)
                        (%dnd-set-effect e (%dnd-has-files e))
                        (dotnet:invoke e "set_Handled" t)))
    (%dnd-add-handler c "DropEvent"
                      (lambda (s e) (declare (ignore s))
                        ;; A dropped folder becomes its media files (top level only, like Open Folder).
                        (let ((paths (loop for p in (%dnd-paths e)
                                           append (if (dotnet:static "System.IO.Directory" "Exists" p)
                                                      (%dir-media-files p)
                                                      (list p)))))
                          (when paths (pane-feed-files pane paths)))
                        (dotnet:invoke e "set_Handled" t)))))

(defun pane-open-files (pane paths)
  "Replace the Playlist with paths and play from the start (e.g. launch arguments)."
  (dolist (p paths) (%add-recent p)) (%commit-recent)
  (setf (pane-playlist pane) paths (pane-index pane) 0 *selected-pane* pane)
  (%apply-selection)
  (pane-play pane (first paths))
  (%refresh-playlist pane))

(defun pane-add-files (pane paths)
  "Drop: append to the existing Playlist. If it was empty (= nothing playing), start playing from the start."
  (dolist (p paths) (%add-recent p)) (%commit-recent)
  (let ((was-empty (null (pane-playlist pane))))
    (setf (pane-playlist pane) (append (pane-playlist pane) paths)
          *selected-pane* pane)
    (%apply-selection)
    (%refresh-playlist pane)
    (when was-empty
      (setf (pane-index pane) 0)
      (pane-play pane (first (pane-playlist pane)))
      (%refresh-playlist pane))))

(defun pane-play-files (pane paths)
  "Append to the existing Playlist, then jump to the first added track and play immediately."
  (when paths
    (dolist (p paths) (%add-recent p)) (%commit-recent)
    (let ((start (length (pane-playlist pane))))
      (setf (pane-playlist pane) (append (pane-playlist pane) paths)
            (pane-index pane) start
            *selected-pane* pane)
      (%apply-selection)
      (pane-play pane (nth start (pane-playlist pane)))
      (%refresh-playlist pane))))

(defun pane-feed-files (pane paths)
  "Common entry point for the open-files operation. *open-mode* switches behavior (:play = play immediately / :append = append)."
  (if (eq *open-mode* :play)
      (pane-play-files pane paths)
      (pane-add-files pane paths)))

(defun pane-play (pane path)
  (handler-case
      (let ((mp (pane-media-player pane)))
        (dotnet:invoke (pane-placeholder pane) "set_IsVisible" nil)
        (dotnet:invoke (pane-video-view pane) "set_IsVisible" t)
        (let ((media (dotnet:new "LibVLCSharp.Shared.Media" (%ensure-libvlc) path
                                 (dotnet:static "LibVLCSharp.Shared.FromType" "FromPath")
                                 #())))
          ;; The marquee settings live on the player and libvlc rebuilds the filter (timeout
          ;; included) with each new video output, so the last OSD would flash again on every
          ;; track. %pane-osd re-enables it.
          (ignore-errors
            (dotnet:invoke mp "SetMarqueeInt"
                           (dotnet:static "LibVLCSharp.Shared.VideoMarqueeOption" "Enable") 0))
          (dotnet:invoke mp "Play" media))
        (setf (pane-source pane) path)
        ;; File name shows in the window title (for the active pane), not the control bar.
        (when (eq pane *selected-pane*) (%update-window-title)))
    (error (e) (log-err "pane-play" e))))

(defun pane-advance (pane)
  "Determine the next track when a track ends (considering Repeat/Shuffle)."
  (let* ((pl (pane-playlist pane)) (n (length pl)) (cur (pane-index pane)))
    (when (> n 0)
      (cond
        ((eq (pane-repeat pane) :one)            ; Repeat One
         (pane-play pane (nth cur pl)))
        ((pane-shuffle pane)                     ; Shuffle
         (let ((j (%random-other n cur)))
           (setf (pane-index pane) j)
           (pane-play pane (nth j pl)) (%refresh-playlist pane)))
        ((< (1+ cur) n)                          ; normal: Next
         (incf (pane-index pane))
         (pane-play pane (nth (pane-index pane) pl)) (%refresh-playlist pane))
        ((eq (pane-repeat pane) :all)            ; end→start (Repeat All)
         (setf (pane-index pane) 0)
         (pane-play pane (first pl)) (%refresh-playlist pane))))))

(defun pane-dispose (pane)
  (ignore-errors (dotnet:invoke (pane-media-player pane) "Stop"))
  (when (%linux-x11-p)
    (ignore-errors
      (dotnet:static "Playa.NativeVideoInputLinux" "Remove"
                     (dotnet:invoke (pane-media-player pane) "get_XWindow"))))
  ;; macOS uses no native hook (Avalonia handles pointer/keys), so nothing to unregister.
  (ignore-errors (dotnet:invoke (pane-video-view pane) "set_MediaPlayer" nil))
  (ignore-errors (dotnet:invoke (pane-media-player pane) "Dispose")))

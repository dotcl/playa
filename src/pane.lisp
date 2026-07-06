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
  strip title play-btn seek seek-fill time-label vol vol-fill
  (volume 100)         ; Volume 0-100 (custom bar. slider removed)
  (seeking nil)
  (mix-id -1)          ; Windows: source id of Playa.Mixer (for per-pane volume)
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
        (title (dotnet:new "Avalonia.Controls.TextBlock"))
        (seek  (dotnet:new "Avalonia.Controls.Grid"))     ; thin track
        (fill  (dotnet:new "Avalonia.Controls.Border"))   ; progress fill
        (tl    (dotnet:new "Avalonia.Controls.TextBlock"))
        (vol   (dotnet:new "Avalonia.Controls.Grid"))     ; volume track (thin)
        (vfill (dotnet:new "Avalonia.Controls.Border")))  ; volume fill
    (setf (pane-play-btn pane) play (pane-title pane) title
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
    (dotnet:invoke title "set_Text" "(empty)")
    (dotnet:invoke title "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke title "set_FontSize" 11d0)
    (dotnet:invoke title "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke title "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 0d0 6d0 0d0))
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
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" play  (dotnet:static "Avalonia.Controls.Dock" "Left"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" plbtn (dotnet:static "Avalonia.Controls.Dock" "Left"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" title (dotnet:static "Avalonia.Controls.Dock" "Left"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" vol   (dotnet:static "Avalonia.Controls.Dock" "Right"))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" tl    (dotnet:static "Avalonia.Controls.Dock" "Right"))
    (let ((c (dotnet:invoke bar "get_Children")))
      (dotnet:invoke c "Add" play)
      (dotnet:invoke c "Add" plbtn)
      (dotnet:invoke c "Add" title)
      (dotnet:invoke c "Add" vol)
      (dotnet:invoke c "Add" tl)
      (dotnet:invoke c "Add" seek))   ; last child = remaining width
    bar))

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

(defun %pane-osd (pane text &optional (ms 1800))
  "Burn a message onto the video as an OSD (libvlc marquee). Visible even in fullscreen.
Not shown for audio-only (no video)."
  (ignore-errors
    (let ((mp (pane-media-player pane)))
      (flet ((mi (opt v) (dotnet:invoke mp "SetMarqueeInt"
                                        (dotnet:static "LibVLCSharp.Shared.VideoMarqueeOption" opt) v)))
        (mi "Enable" 1) (mi "Size" 28) (mi "Position" 4) (mi "Timeout" ms)
        (dotnet:invoke mp "SetMarqueeString"
                       (dotnet:static "LibVLCSharp.Shared.VideoMarqueeOption" "Text") text)))))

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

;;; --- Playlist side panel (inside pane, collapsible) -----------------------
(defun %build-playlist-panel ()
  "The single shared Playlist panel docked at the window's left. Header (title/column headings) +
   scrollable row list. Hidden by default. Always reflects the selected pane (see %sync-shared-panels)."
  (let ((border (dotnet:new "Avalonia.Controls.Border"))
        (dock   (dotnet:new "Avalonia.Controls.DockPanel"))
        (header (dotnet:new "Avalonia.Controls.StackPanel"))
        (scroll (dotnet:new "Avalonia.Controls.ScrollViewer"))
        (stack  (dotnet:new "Avalonia.Controls.StackPanel")))
    (setf *pl-panel* border *pl-list* stack)
    (dotnet:invoke border "set_Width" 240d0)
    (dotnet:invoke border "set_IsVisible" nil)
    ;; dark gray background + a divider line on the right to distinguish from the video (black bars).
    (let ((bg (dotnet:new "Avalonia.Media.SolidColorBrush")))
      (dotnet:invoke bg "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#202024"))
      (dotnet:invoke border "set_Background" bg))
    (dotnet:invoke border "set_BorderBrush" (brush "Gray"))
    (dotnet:invoke border "set_BorderThickness" (dotnet:new "Avalonia.Thickness" 0d0 0d0 1d0 0d0))
    ;; Header: title row ["Playlist" + Repeat/Shuffle buttons] + column headings.
    (let ((trow (dotnet:new "Avalonia.Controls.DockPanel"))
          (btns (dotnet:new "Avalonia.Controls.StackPanel"))
          (rpt  (dotnet:new "Avalonia.Controls.Button"))
          (shf  (dotnet:new "Avalonia.Controls.Button"))
          (ttl  (dotnet:new "Avalonia.Controls.TextBlock"))
          (cols (dotnet:new "Avalonia.Controls.DockPanel"))
          (ch-t (dotnet:new "Avalonia.Controls.TextBlock"))
          (ch-d (dotnet:new "Avalonia.Controls.TextBlock")))
      (setf *pl-repeat-btn* rpt *pl-shuffle-btn* shf)
      (dotnet:invoke ttl "set_Text" "Playlist")
      (dotnet:invoke ttl "set_FontWeight" (dotnet:static "Avalonia.Media.FontWeight" "Bold"))
      (dotnet:invoke ttl "set_Foreground" (brush "White"))
      (dotnet:invoke ttl "set_VerticalAlignment" (valign "Center"))
      (dotnet:invoke ttl "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 4d0 6d0 2d0))
      ;; Repeat/Shuffle buttons (right-aligned).
      (dolist (b (list rpt shf))
        (dotnet:invoke b "set_FontSize" 10d0)
        (dotnet:invoke b "set_Padding" (dotnet:new "Avalonia.Thickness" 4d0 1d0 4d0 1d0))
        (dotnet:invoke b "set_Margin" (dotnet:new "Avalonia.Thickness" 2d0 2d0 2d0 2d0)))
      (dotnet:invoke rpt "set_Content" (%repeat-label (if (%sel) (pane-repeat (%sel)) :off)))
      (dotnet:invoke shf "set_Content" (if (and (%sel) (pane-shuffle (%sel))) "Shuffle:On" "Shuffle:Off"))
      (dotnet:add-event rpt "Click" (lambda (s e) (declare (ignore s e)) (when (%sel) (%cycle-repeat (%sel)))))
      (dotnet:add-event shf "Click" (lambda (s e) (declare (ignore s e)) (when (%sel) (%toggle-shuffle (%sel)))))
      (dotnet:invoke btns "set_Orientation" (dotnet:static "Avalonia.Layout.Orientation" "Horizontal"))
      (let ((bc (dotnet:invoke btns "get_Children"))) (dotnet:invoke bc "Add" rpt) (dotnet:invoke bc "Add" shf))
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" btns (dotnet:static "Avalonia.Controls.Dock" "Right"))
      (let ((tc (dotnet:invoke trow "get_Children"))) (dotnet:invoke tc "Add" btns) (dotnet:invoke tc "Add" ttl))
      (dotnet:invoke ch-t "set_Text" "Title")
      (dotnet:invoke ch-d "set_Text" "Length")
      (dolist (x (list ch-t ch-d))
        (dotnet:invoke x "set_FontSize" 10d0)
        (dotnet:invoke x "set_Foreground" (brush "Gray")))
      (dotnet:invoke ch-t "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 0d0 6d0 2d0))
      (dotnet:invoke ch-d "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 0d0 6d0 2d0))
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" ch-d (dotnet:static "Avalonia.Controls.Dock" "Right"))
      (let ((cc (dotnet:invoke cols "get_Children")))
        (dotnet:invoke cc "Add" ch-d) (dotnet:invoke cc "Add" ch-t))
      ;; divider line below the column headings.
      (dotnet:invoke header "set_Background" (let ((b (dotnet:new "Avalonia.Media.SolidColorBrush")))
                                              (dotnet:invoke b "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#2C2C32")) b))
      (let ((hc (dotnet:invoke header "get_Children")))
        (dotnet:invoke hc "Add" trow) (dotnet:invoke hc "Add" cols)))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" header (dotnet:static "Avalonia.Controls.Dock" "Top"))
    (dotnet:invoke scroll "set_Content" stack)
    (let ((dc (dotnet:invoke dock "get_Children")))
      (dotnet:invoke dc "Add" header)
      (dotnet:invoke dc "Add" scroll))
    (dotnet:invoke border "set_Child" dock)
    ;; Right-click on the panel's empty area: show the Playlist menu instead of the pane (split) menu.
    (let ((pmenu (dotnet:new "Avalonia.Controls.MenuFlyout")))
      (flet ((mi (label fn)
               (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
                 (dotnet:invoke it "set_Header" label)
                 (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
                 (dotnet:invoke (dotnet:invoke pmenu "get_Items") "Add" it))))
        (mi "Clear all"      (lambda () (when (%sel) (%playlist-clear (%sel)))))
        (mi "Hide Playlist"  (lambda () (when (%sel) (%toggle-playlist (%sel))))))
      (dotnet:add-event border "ContextRequested"
                        (lambda (s e) (declare (ignore s))
                          (ignore-errors (dotnet:invoke pmenu "ShowAt" border t))
                          (dotnet:invoke e "set_Handled" t))))
    border))

(defun %evt-y (e rel)
  "The Y coordinate of PointerEventArgs e relative to rel."
  (dotnet:invoke (dotnet:invoke e "GetPosition" rel) "get_Y"))

(defun %evt-xy (e rel)
  "(values X Y) of PointerEventArgs e relative to rel."
  (let ((p (dotnet:invoke e "GetPosition" rel)))
    (values (dotnet:invoke p "get_X") (dotnet:invoke p "get_Y"))))

(defun %ghost-pos (x y)
  (when *pl-ghost*
    (dotnet:static "Avalonia.Controls.Canvas" "SetLeft" *pl-ghost* (coerce (+ x 12) 'double-float))
    (dotnet:static "Avalonia.Controls.Canvas" "SetTop"  *pl-ghost* (coerce (+ y 6) 'double-float))))

(defun %ghost-show (text x y)
  "Show the drag ghost (the grabbed track-name chip) on the overlay at the cursor position."
  (ignore-errors
    (when *overlay*
      (let ((b  (dotnet:new "Avalonia.Controls.Border"))
            (tb (dotnet:new "Avalonia.Controls.TextBlock")))
        (dotnet:invoke tb "set_Text" text)
        (dotnet:invoke tb "set_Foreground" (brush "White"))
        (dotnet:invoke tb "set_FontSize" 11d0)
        (dotnet:invoke b "set_Child" tb)
        (dotnet:invoke b "set_Background" (brush "DimGray"))
        (dotnet:invoke b "set_BorderBrush" (brush "SteelBlue"))
        (dotnet:invoke b "set_BorderThickness" (thickness 1))
        (dotnet:invoke b "set_Padding" (dotnet:new "Avalonia.Thickness" 8d0 3d0 8d0 3d0))
        (dotnet:invoke b "set_Opacity" 0.9d0)
        (dotnet:invoke b "set_IsHitTestVisible" nil)
        (setf *pl-ghost* b)
        (%ghost-pos x y)
        (dotnet:invoke (dotnet:invoke *overlay* "get_Children") "Add" b)))))

(defun %ghost-hide ()
  (ignore-errors
    (when (and *overlay* *pl-ghost*)
      (dotnet:invoke (dotnet:invoke *overlay* "get_Children") "Remove" *pl-ghost*)))
  (setf *pl-ghost* nil))

(defun %pl-index-at (pane y)
  "The index of the row that the Y coordinate falls on within the Playlist stack. The last row if below the bottom edge."
  (let* ((stack *pl-list*)
         (kids  (dotnet:invoke stack "get_Children"))
         (n     (dotnet:invoke kids "get_Count")))
    (loop for k below n
          for b = (dotnet:invoke (dotnet:invoke kids "get_Item" k) "get_Bounds")
          when (< y (+ (dotnet:invoke b "get_Y") (dotnet:invoke b "get_Height")))
            return k
          finally (return (max 0 (1- n))))))

(defun %pl-set-target (pane idx)
  "Highlight the drop target row idx (clear the previous highlight). idx<0 clears all."
  (let* ((stack *pl-list*)
         (kids  (dotnet:invoke stack "get_Children"))
         (n     (dotnet:invoke kids "get_Count")))
    (unless (eql idx *pl-hl-index*)
      (when (and (>= *pl-hl-index* 0) (< *pl-hl-index* n))
        (ignore-errors (dotnet:invoke (dotnet:invoke kids "get_Item" *pl-hl-index*)
                                      "set_Background" (brush "Transparent"))))
      (setf *pl-hl-index* idx)
      (when (and (>= idx 0) (< idx n))
        (ignore-errors (dotnet:invoke (dotnet:invoke kids "get_Item" idx)
                                      "set_Background" (brush "SteelBlue")))))))

(defun %playlist-reorder (pane from to)
  "Move the track at index from to position to. The current-track index follows by re-locating the track."
  (let* ((pl (copy-list (pane-playlist pane)))
         (n  (length pl)))
    (when (and (>= from 0) (< from n) (>= to 0) (< to n) (/= from to))
      (let* ((cur  (nth (pane-index pane) pl))
             (item (nth from pl))
             (rest (append (subseq pl 0 from) (subseq pl (1+ from))))
             (ins  (min to (length rest)))
             (new  (append (subseq rest 0 ins) (list item) (subseq rest ins))))
        (setf (pane-playlist pane) new
              (pane-index pane) (or (position cur new :test #'equal) (pane-index pane)))
        (%refresh-playlist pane)))))

(defun %pl-row (pane i path current cursor)
  "One Playlist row: [Title (click to Play) ...... Length]. Right-click for the Play/Delete menu.
   cursor=t marks the focus cursor row (background highlight)."
  (let ((row   (dotnet:new "Avalonia.Controls.DockPanel"))
        (title (dotnet:new "Avalonia.Controls.TextBlock"))
        (dur   (dotnet:new "Avalonia.Controls.TextBlock"))
        (menu  (dotnet:new "Avalonia.Controls.MenuFlyout")))
    ;; make the whole row (including the gap between title and length) hit-testable (a null background lets the gap pass through).
    ;; the focus cursor row is highlighted by background.
    (dotnet:invoke row "set_Background" (if cursor (brush "DarkSlateBlue") (brush "Transparent")))
    (dotnet:invoke title "set_Text" (%basename path))
    (dotnet:invoke title "set_FontSize" 11d0)
    (dotnet:invoke title "set_Foreground" (if current (brush "Gold") (brush "Gainsboro")))
    (dotnet:invoke title "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke title "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 2d0 6d0 2d0))
    (dotnet:invoke title "set_TextTrimming" (dotnet:static "Avalonia.Media.TextTrimming" "CharacterEllipsis"))
    (dotnet:invoke dur "set_Text" (%track-dur-str pane path))
    (dotnet:invoke dur "set_FontSize" 11d0)
    (dotnet:invoke dur "set_Foreground" (brush "Gray"))
    (dotnet:invoke dur "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke dur "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 2d0 6d0 2d0))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" dur (dotnet:static "Avalonia.Controls.Dock" "Right"))
    ;; right-click menu (Play / Delete). Catch ContextRequested on the row and don't propagate to the pane menu.
    (flet ((mi (label fn)
             (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
               (dotnet:invoke it "set_Header" label)
               (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
               (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" it))))
      (mi "Play" (lambda () (%playlist-jump pane i)))
      (mi "Move up" (lambda () (%playlist-move pane i -1)))
      (mi "Move down" (lambda () (%playlist-move pane i 1)))
      (mi "Delete" (lambda () (%playlist-remove pane i))))
    (dotnet:add-event row "ContextRequested"
                      (lambda (s e) (declare (ignore s))
                        (ignore-errors (dotnet:invoke menu "ShowAt" row t))
                        (dotnet:invoke e "set_Handled" t)))
    ;; left button: reorder by drag & drop (custom). Don't jump immediately on press;
    ;; if the movement is below the threshold, jump on release = behave as the conventional click-to-play.
    (dotnet:add-event row "PointerPressed"
                      (lambda (s e) (declare (ignore s))
                        (when (ignore-errors
                                (dotnet:invoke (dotnet:invoke (dotnet:invoke e "GetCurrentPoint" row)
                                                              "get_Properties")
                                               "get_IsLeftButtonPressed"))
                          (setf *pl-drag-pane* pane *pl-drag-from* i *pl-drag-moved* nil
                                *pl-drag-row* row *pl-drag-y0* (%evt-y e *pl-list*))
                          (ignore-errors (dotnet:invoke (dotnet:invoke e "get_Pointer") "Capture" row)))))
    (dotnet:add-event row "PointerMoved"
                      (lambda (s e) (declare (ignore s))
                        (when (and (eq *pl-drag-pane* pane) (>= *pl-drag-from* 0))
                          (let ((y (%evt-y e *pl-list*)))
                            ;; once past the threshold, confirm drag: make the grabbed row semi-transparent + cursor-following ghost.
                            (when (and (not *pl-drag-moved*) (> (abs (- y *pl-drag-y0*)) 4d0))
                              (setf *pl-drag-moved* t)
                              (when *pl-drag-row* (ignore-errors (dotnet:invoke *pl-drag-row* "set_Opacity" 0.4d0)))
                              (multiple-value-bind (gx gy) (%evt-xy e *overlay*) (%ghost-show (%basename path) gx gy)))
                            ;; highlight the drop target row + move the ghost.
                            (when *pl-drag-moved*
                              (multiple-value-bind (gx gy) (%evt-xy e *overlay*) (%ghost-pos gx gy))
                              (%pl-set-target pane (%pl-index-at pane y)))))))
    (dotnet:add-event row "PointerReleased"
                      (lambda (s e) (declare (ignore s))
                        (when (and (eq *pl-drag-pane* pane) (>= *pl-drag-from* 0))
                          (let ((from *pl-drag-from*) (moved *pl-drag-moved*)
                                (to   (%pl-index-at pane (%evt-y e *pl-list*))))
                            (ignore-errors (dotnet:invoke (dotnet:invoke e "get_Pointer") "Capture" nil))
                            ;; restore visual state (rows are rebuilt on reorder, but restore explicitly for the jump case).
                            (%ghost-hide)
                            (%pl-set-target pane -1)
                            (when *pl-drag-row* (ignore-errors (dotnet:invoke *pl-drag-row* "set_Opacity" 1.0d0)))
                            (setf *pl-drag-pane* nil *pl-drag-from* -1 *pl-drag-moved* nil *pl-drag-row* nil)
                            (if moved (%playlist-reorder pane from to) (%playlist-jump pane from))))))
    (let ((c (dotnet:invoke row "get_Children")))
      (dotnet:invoke c "Add" dur)
      (dotnet:invoke c "Add" title))
    row))

(defun %refresh-playlist (pane)
  "Rebuild the shared Playlist rows from pane's contents (highlight the current track).
   The panel is shared, so only the selected pane draws into it; others are a no-op."
  (let ((stack *pl-list*))
    (when (and stack (eq pane *selected-pane*))
      (let ((kids (dotnet:invoke stack "get_Children")))
        (dotnet:invoke kids "Clear")
        (loop for path in (pane-playlist pane) for i from 0
              for cursor = (and *pl-focus* (eq pane *selected-pane*) (= i (pane-pl-cursor pane)))
              do (dotnet:invoke kids "Add" (%pl-row pane i path (= i (pane-index pane)) cursor)))))))

(defun %pl-bring-into-view (pane)
  "Scroll the cursor row into view."
  (ignore-errors
    (let* ((kids (dotnet:invoke *pl-list* "get_Children"))
           (i    (pane-pl-cursor pane)))
      (when (and (>= i 0) (< i (dotnet:invoke kids "get_Count")))
        (dotnet:invoke (dotnet:invoke kids "get_Item" i) "BringIntoView")))))

(defun %pl-cursor-move (pane delta)
  "Move the focus cursor by delta (clamped)."
  (let ((n (length (pane-playlist pane))))
    (when (plusp n)
      (setf (pane-pl-cursor pane) (max 0 (min (1- n) (+ (pane-pl-cursor pane) delta))))
      (%refresh-playlist pane)
      (%pl-bring-into-view pane))))

(defun %pl-cursor-reorder (pane delta)
  "Move the cursor row by delta (-1 up / +1 down) to reorder, with the cursor following."
  (let* ((i (pane-pl-cursor pane)) (j (+ i delta)) (n (length (pane-playlist pane))))
    (when (and (>= j 0) (< j n))
      (%playlist-reorder pane i j)
      (setf (pane-pl-cursor pane) j)
      (%refresh-playlist pane)
      (%pl-bring-into-view pane))))

(defun %pl-delete-cursor (pane)
  "Playlist focus: delete the cursor row and clamp the cursor."
  (%playlist-remove pane (pane-pl-cursor pane))
  (setf (pane-pl-cursor pane) (max 0 (min (pane-pl-cursor pane) (max 0 (1- (length (pane-playlist pane)))))))
  (%refresh-playlist pane))

(defun %playlist-jump (pane i)
  "Jump to and play index i in the Playlist."
  (let ((pl (pane-playlist pane)))
    (when (and (>= i 0) (< i (length pl)))
      (setf (pane-index pane) i)
      (pane-play pane (nth i pl))
      (%refresh-playlist pane))))

(defun %playlist-remove (pane i)
  "Delete index i from the Playlist. If the current track is removed, play the same position (next) if possible; Stop if empty."
  (let* ((pl (pane-playlist pane))
         (n  (length pl)))
    (when (and (>= i 0) (< i n))
      (setf (pane-playlist pane) (append (subseq pl 0 i) (subseq pl (1+ i))))
      (let ((new (pane-playlist pane)) (cur (pane-index pane)))
        (cond ((null new)
               (setf (pane-index pane) 0)
               (ignore-errors (dotnet:invoke (pane-media-player pane) "Stop")))
              ((< i cur) (decf (pane-index pane)))
              ((= i cur)
               (setf (pane-index pane) (min cur (1- (length new))))
               (pane-play pane (nth (pane-index pane) new)))))
      (%refresh-playlist pane))))

(defun %playlist-clear (pane)
  "Empty the Playlist and Stop."
  (ignore-errors (dotnet:invoke (pane-media-player pane) "Stop"))
  (setf (pane-playlist pane) nil (pane-index pane) 0 (pane-source pane) nil)
  (ignore-errors (dotnet:invoke (pane-title pane) "set_Text" "(empty)"))
  (%refresh-playlist pane))

(defun %toggle-playlist (pane)
  "Show/hide the shared Playlist panel for pane. Shown = focus ON (hjkl move the cursor), hidden = OFF.
   Mutually exclusive with the Recent panel. Kick off length parsing for each track only when showing."
  (let ((vis (not (ignore-errors (dotnet:invoke *pl-panel* "get_IsVisible")))))
    ;; the two side panels share the left edge: opening one closes the other.
    (ignore-errors (dotnet:invoke *recent-panel* "set_IsVisible" nil))
    (setf *recent-focus* nil)
    (ignore-errors (dotnet:invoke *pl-panel* "set_IsVisible" vis))
    (setf *pl-focus* vis)
    (when vis
      (setf (pane-pl-cursor pane) (max 0 (min (pane-index pane) (max 0 (1- (length (pane-playlist pane)))))))
      (%sync-pl-buttons pane)
      (%kick-durations pane))
    (%refresh-playlist pane)
    (when vis (%pl-bring-into-view pane))))

(defun %sync-pl-buttons (pane)
  "Reflect pane's Repeat/Shuffle state onto the shared Playlist header buttons."
  (ignore-errors (dotnet:invoke *pl-repeat-btn* "set_Content" (%repeat-label (pane-repeat pane))))
  (ignore-errors (dotnet:invoke *pl-shuffle-btn* "set_Content"
                                (if (pane-shuffle pane) "Shuffle:On" "Shuffle:Off"))))

;;; --- Recent Files side panel (inside pane, collapsible) ------------------
(defun %recent-open (pane i)
  "Open index i of *recent* in pane (following *open-mode*)."
  (let ((path (nth i *recent*)))
    (when (and path (%file-exists path))
      (setf *selected-pane* pane)
      (pane-feed-files pane (list path)))))

(defun %recent-remove (pane i)
  "Remove index i from *recent*, along with its history entry."
  (when (and (>= i 0) (< i (length *recent*)))
    (setf *recent* (append (subseq *recent* 0 i) (subseq *recent* (1+ i))))
    (ignore-errors (%save-recent) (%refresh-native-recent-menu))
    (setf (pane-recent-cursor pane) (max 0 (min (pane-recent-cursor pane) (max 0 (1- (length *recent*))))))
    (%refresh-all-recent)))

(defun %recent-clear (pane)
  (setf *recent* nil)
  (ignore-errors (%save-recent) (%refresh-native-recent-menu))
  (setf (pane-recent-cursor pane) 0)
  (%refresh-all-recent))

(defun %recent-row (pane i path cursor)
  "One Recent panel row: file name. Left-click to open. Right-click for Open / Remove from history."
  (let ((row   (dotnet:new "Avalonia.Controls.DockPanel"))
        (title (dotnet:new "Avalonia.Controls.TextBlock"))
        (menu  (dotnet:new "Avalonia.Controls.MenuFlyout")))
    (dotnet:invoke row "set_Background" (if cursor (brush "DarkSlateBlue") (brush "Transparent")))
    (dotnet:invoke title "set_Text" (%basename path))
    (dotnet:invoke title "set_FontSize" 11d0)
    (dotnet:invoke title "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke title "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke title "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 2d0 6d0 2d0))
    (dotnet:invoke title "set_TextTrimming" (dotnet:static "Avalonia.Media.TextTrimming" "CharacterEllipsis"))
    (flet ((mi (label fn)
             (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
               (dotnet:invoke it "set_Header" label)
               (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
               (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" it))))
      (mi "Open"               (lambda () (%recent-open pane i)))
      (mi "Remove from history" (lambda () (%recent-remove pane i))))
    (dotnet:add-event row "ContextRequested"
                      (lambda (s e) (declare (ignore s))
                        (ignore-errors (dotnet:invoke menu "ShowAt" row t))
                        (dotnet:invoke e "set_Handled" t)))
    (dotnet:add-event row "PointerPressed"
                      (lambda (s e) (declare (ignore s))
                        (when (ignore-errors
                                (dotnet:invoke (dotnet:invoke (dotnet:invoke e "GetCurrentPoint" row)
                                                              "get_Properties")
                                               "get_IsLeftButtonPressed"))
                          (%recent-open pane i))))
    (let ((c (dotnet:invoke row "get_Children"))) (dotnet:invoke c "Add" title))
    row))

(defun %refresh-recent-list (pane)
  "Rebuild the shared Recent rows from *recent* (highlight the focus cursor).
   The panel is shared, so only the selected pane draws into it; others are a no-op."
  (let ((stack *recent-list*))
    (when (and stack (eq pane *selected-pane*))
      (let ((kids (dotnet:invoke stack "get_Children")))
        (dotnet:invoke kids "Clear")
        (loop for path in *recent* for i from 0
              for cursor = (and *recent-focus* (= i (pane-recent-cursor pane)))
              do (dotnet:invoke kids "Add" (%recent-row pane i path cursor)))))))

(defun %refresh-all-recent ()
  "Recent content is global; refresh the shared panel against the selected pane."
  (when *selected-pane* (ignore-errors (%refresh-recent-list *selected-pane*))))

(defun %recent-bring-into-view (pane)
  (ignore-errors
    (let* ((kids (dotnet:invoke *recent-list* "get_Children"))
           (i    (pane-recent-cursor pane)))
      (when (and (>= i 0) (< i (dotnet:invoke kids "get_Count")))
        (dotnet:invoke (dotnet:invoke kids "get_Item" i) "BringIntoView")))))

(defun %recent-cursor-move (pane delta)
  (let ((n (length *recent*)))
    (when (plusp n)
      (setf (pane-recent-cursor pane) (max 0 (min (1- n) (+ (pane-recent-cursor pane) delta))))
      (%refresh-recent-list pane)
      (%recent-bring-into-view pane))))

(defun %toggle-recent (pane)
  "Show/hide the shared Recent panel for pane. Shown = focus ON (hjkl move the cursor, clears Playlist focus).
   Mutually exclusive with the Playlist panel."
  (let ((vis (not (ignore-errors (dotnet:invoke *recent-panel* "get_IsVisible")))))
    ;; the two side panels share the left edge: opening one closes the other.
    (ignore-errors (dotnet:invoke *pl-panel* "set_IsVisible" nil))
    (setf *pl-focus* nil)
    (ignore-errors (dotnet:invoke *recent-panel* "set_IsVisible" vis))
    (setf *recent-focus* vis)
    (when vis (setf (pane-recent-cursor pane) 0))
    (%refresh-recent-list pane)
    (%refresh-playlist pane)         ; clear the cursor display on the Playlist side
    (when vis (%recent-bring-into-view pane))))

(defun %build-recent-panel ()
  "The single shared \"Recent Files\" panel docked at the window's left. Hidden by default.
   Its content is the global *recent* list, identical regardless of which pane is selected."
  (let ((border (dotnet:new "Avalonia.Controls.Border"))
        (dock   (dotnet:new "Avalonia.Controls.DockPanel"))
        (header (dotnet:new "Avalonia.Controls.StackPanel"))
        (scroll (dotnet:new "Avalonia.Controls.ScrollViewer"))
        (stack  (dotnet:new "Avalonia.Controls.StackPanel")))
    (setf *recent-panel* border *recent-list* stack)
    (dotnet:invoke border "set_Width" 240d0)
    (dotnet:invoke border "set_IsVisible" nil)
    (let ((bg (dotnet:new "Avalonia.Media.SolidColorBrush")))
      (dotnet:invoke bg "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#202024"))
      (dotnet:invoke border "set_Background" bg))
    (dotnet:invoke border "set_BorderBrush" (brush "Gray"))
    (dotnet:invoke border "set_BorderThickness" (dotnet:new "Avalonia.Thickness" 0d0 0d0 1d0 0d0))
    (let ((ttl (dotnet:new "Avalonia.Controls.TextBlock")))
      (dotnet:invoke ttl "set_Text" "Recent Files")
      (dotnet:invoke ttl "set_FontWeight" (dotnet:static "Avalonia.Media.FontWeight" "Bold"))
      (dotnet:invoke ttl "set_Foreground" (brush "White"))
      (dotnet:invoke ttl "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 4d0 6d0 4d0))
      (dotnet:invoke header "set_Background"
                     (let ((b (dotnet:new "Avalonia.Media.SolidColorBrush")))
                       (dotnet:invoke b "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#2C2C32")) b))
      (dotnet:invoke (dotnet:invoke header "get_Children") "Add" ttl))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" header (dotnet:static "Avalonia.Controls.Dock" "Top"))
    (dotnet:invoke scroll "set_Content" stack)
    (let ((dc (dotnet:invoke dock "get_Children")))
      (dotnet:invoke dc "Add" header)
      (dotnet:invoke dc "Add" scroll))
    (dotnet:invoke border "set_Child" dock)
    (let ((pmenu (dotnet:new "Avalonia.Controls.MenuFlyout")))
      (flet ((mi (label fn)
               (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
                 (dotnet:invoke it "set_Header" label)
                 (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
                 (dotnet:invoke (dotnet:invoke pmenu "get_Items") "Add" it))))
        (mi "Clear history" (lambda () (when (%sel) (%recent-clear (%sel)))))
        (mi "Close"         (lambda () (when (%sel) (%toggle-recent (%sel))))))
      (dotnet:add-event border "ContextRequested"
                        (lambda (s e) (declare (ignore s))
                          (ignore-errors (dotnet:invoke pmenu "ShowAt" border t))
                          (dotnet:invoke e "set_Handled" t))))
    border))

;;; --- Repeat / Shuffle / reorder ----------------------------------
(defun %repeat-label (mode)
  (ecase mode (:off "Repeat:Off") (:all "Repeat:All") (:one "Repeat:One")))

(defun %cycle-repeat (pane)
  (setf (pane-repeat pane) (ecase (pane-repeat pane) (:off :all) (:all :one) (:one :off)))
  ;; the header button is shared; only update it when this pane is the one on display.
  (when (eq pane *selected-pane*)
    (ignore-errors (dotnet:invoke *pl-repeat-btn* "set_Content" (%repeat-label (pane-repeat pane))))))

(defun %toggle-shuffle (pane)
  (setf (pane-shuffle pane) (not (pane-shuffle pane)))
  (when (eq pane *selected-pane*)
    (ignore-errors (dotnet:invoke *pl-shuffle-btn* "set_Content"
                                  (if (pane-shuffle pane) "Shuffle:On" "Shuffle:Off")))))

(defun %random-other (n cur)
  "A random number in 0..n-1 other than cur (cur if n<=1)."
  (if (<= n 1) cur
      (let ((j (random n))) (loop while (= j cur) do (setf j (random n))) j)))

(defun %pane-prev (pane)
  "Go to the Previous track (do nothing if at the first)."
  (let ((i (1- (pane-index pane))))
    (when (>= i 0) (%playlist-jump pane i))))

(defun %playlist-move (pane i dir)
  "Swap index i toward dir (-1 up / +1 down). The current-track index follows."
  (let* ((pl (pane-playlist pane)) (j (+ i dir)))
    (when (and (>= i 0) (< i (length pl)) (>= j 0) (< j (length pl)))
      (rotatef (nth i pl) (nth j pl))
      (cond ((= (pane-index pane) i) (setf (pane-index pane) j))
            ((= (pane-index pane) j) (setf (pane-index pane) i)))
      (%refresh-playlist pane))))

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
                        (let ((paths (%dnd-paths e)))
                          (when paths (pane-add-files pane paths)))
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
          (dotnet:invoke mp "Play" media))
        (setf (pane-source pane) path)
        (ignore-errors (dotnet:invoke (pane-title pane) "set_Text" (%basename path))))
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

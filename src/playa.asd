;;;; player system definition. :components is the load order (earlier special variables/functions affect later ones).
(defsystem "playa"
  :description "Video/music player built with dotcl + Avalonia + LibVLCSharp (emacs-style tiling splits)"
  :author "SANO Masatoshi <snmsts@gmail.com>"
  :maintainer "SANO Masatoshi <snmsts@gmail.com>"
  :license "MIT"
  ;; Keep in step with playa.csproj <Version> (the About dialog prefers the binary's value).
  :version "0.1"
  :depends-on ("dotnet-class")
  :components ((:file "package")
               (:file "util")    ; Global special variables + small helpers (brush/align/log-err/%ui-post)
               (:file "dnd")     ; Generic drag & drop helpers for Avalonia 12
               (:file "pane")    ; pane = VideoView + MediaPlayer + playlist. Creation/playback/drop handling
               (:file "playlist"); Shared Playlist side panel + repeat/shuffle/reorder
               (:file "recent-panel") ; Shared Recent Files side panel
               (:file "meta")    ; Per-file metadata keyed by content id (scenes etc.)
               (:file "tree")    ; Split tree (derived from plugh) + in-place rearrangement + split/close commands
               (:file "transport"); Bottom transport bar (selected pane's playback/seek/volume)
               (:file "app")))   ; Avalonia.Application emit + build-main-window + run-playa

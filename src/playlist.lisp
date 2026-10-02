;;;; playlist.lisp — the shared Playlist side panel + per-pane repeat / shuffle / reorder.
;;;;
;;;; Split out of pane.lisp: there is exactly one Playlist panel for the whole window,
;;;; docked at its left, which re-targets to whichever pane is selected
;;;; (see %sync-shared-panels). Keeping it next to pane construction obscured that.
(in-package :playa)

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

(defun %pl-drop-pane (e row)
  "The pane under the pointer of PointerEventArgs e (row holds the capture), or nil.
   The Playlist panel sits outside every pane, so nil also means 'still over the list'."
  (ignore-errors
    (multiple-value-bind (x y) (%pointer-screen-xy e row)
      (%pane-at-point x y))))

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
                          (multiple-value-bind (x0 y0) (%evt-xy e *overlay*)
                            (setf *pl-drag-pane* pane *pl-drag-from* i *pl-drag-moved* nil
                                  *pl-drag-row* row *pl-drag-x0* x0 *pl-drag-y0* y0 *pl-drag-target* nil))
                          (ignore-errors (dotnet:invoke (dotnet:invoke e "get_Pointer") "Capture" row)))))
    (dotnet:add-event row "PointerMoved"
                      (lambda (s e) (declare (ignore s))
                        (when (and (eq *pl-drag-pane* pane) (>= *pl-drag-from* 0))
                          (multiple-value-bind (gx gy) (%evt-xy e *overlay*)
                            ;; once past the threshold (either axis: a drag toward a pane is mostly sideways),
                            ;; confirm drag: make the grabbed row semi-transparent + cursor-following ghost.
                            (when (and (not *pl-drag-moved*)
                                       (or (> (abs (- gx *pl-drag-x0*)) 4d0) (> (abs (- gy *pl-drag-y0*)) 4d0)))
                              (setf *pl-drag-moved* t)
                              (when *pl-drag-row* (ignore-errors (dotnet:invoke *pl-drag-row* "set_Opacity" 0.4d0)))
                              (%ghost-show (%basename path) gx gy))
                            ;; move the ghost; over a pane, frame it as the drop target, else highlight the target row.
                            (when *pl-drag-moved*
                              (%ghost-pos gx gy)
                              (let ((tgt (%pl-drop-pane e row)))
                                (unless (eq tgt *pl-drag-target*)
                                  (setf *pl-drag-target* tgt)
                                  (%pane-borders (unless (eq tgt pane) tgt)))
                                (%pl-set-target pane (if tgt -1 (%pl-index-at pane (%evt-y e *pl-list*))))))))))
    (dotnet:add-event row "PointerReleased"
                      (lambda (s e) (declare (ignore s))
                        (when (and (eq *pl-drag-pane* pane) (>= *pl-drag-from* 0))
                          (let ((from *pl-drag-from*) (moved *pl-drag-moved*)
                                (to   (%pl-index-at pane (%evt-y e *pl-list*)))
                                (tgt  (and *pl-drag-moved* (%pl-drop-pane e row))))
                            (ignore-errors (dotnet:invoke (dotnet:invoke e "get_Pointer") "Capture" nil))
                            ;; restore visual state (rows are rebuilt on reorder, but restore explicitly for the jump case).
                            (%ghost-hide)
                            (%pl-set-target pane -1)
                            (when *pl-drag-target* (%pane-borders nil))
                            (when *pl-drag-row* (ignore-errors (dotnet:invoke *pl-drag-row* "set_Opacity" 1.0d0)))
                            (setf *pl-drag-pane* nil *pl-drag-from* -1 *pl-drag-moved* nil *pl-drag-row* nil
                                  *pl-drag-target* nil)
                            (cond ((not moved) (%playlist-jump pane from))
                                  ;; dropped on a pane: copy the track there, following *open-mode*; its own pane is a no-op.
                                  (tgt (unless (eq tgt pane) (pane-feed-files tgt (list path))))
                                  (t (%playlist-reorder pane from to)))))))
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
  (when (eq pane *selected-pane*) (%update-window-title))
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

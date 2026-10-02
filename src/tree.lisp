;;;; tree.lisp — emacs-style tiling split tree (derived from plugh window.lisp).
;;;;
;;;; Tree: Leaf = pane struct / Split = (:split orient child1 child2 ...).
;;;;   orient ∈ :rows (stacked vertically) / :cols (arranged horizontally).
;;;; Unlike plugh, leaves are panes (whose control is pane-container), not EditorViews.
;;;; Layout changes are done in %rebuild, but to avoid the playing video surface
;;;; jittering when re-parented, we pause during the reshuffle and resume right after.
(in-package :playa)

(defun %split-p (node) (and (consp node) (eq (car node) :split)))

(defun %leaves (node)
  (if (%split-p node)
      (loop for c in (cddr node) append (%leaves c))
      (list node)))

(defun %replace-leaf (node old new)
  "Replace leaf old with subtree new in tree node."
  (cond ((eq node old) new)
        ((%split-p node)
         (list* :split (cadr node) (mapcar (lambda (c) (%replace-leaf c old new)) (cddr node))))
        (t node)))

(defun %remove-leaf (node leaf)
  "Return the tree with leaf removed (a Split left with one child is collapsed). nil if everything is gone."
  (cond ((eq node leaf) nil)
        ((%split-p node)
         (let ((kids (loop for c in (cddr node) for r = (%remove-leaf c leaf) when r collect r)))
           (cond ((null kids) nil)
                 ((null (cdr kids)) (car kids))
                 (t (list* :split (cadr node) kids)))))
        (t node)))

(defun %next-pane ()
  (let ((ls (%leaves *root*)))
    (or (cadr (member *selected-pane* ls)) (car ls))))

(defun %prev-pane-leaf ()
  "The pane before the selected one in document order (wraps to the last)."
  (let* ((ls (%leaves *root*))
         (pos (position *selected-pane* ls)))
    (if (and pos (> pos 0)) (nth (1- pos) ls) (car (last ls)))))

;;; --- Selection highlight ----------------------------------------------------
(defun %update-window-title ()
  "Show the active pane's playing file in the window title (bare basename), or \"playa\" when none.
   The file name is not in the per-pane control bar (it pushed the seek track out); this is where it
   lives, VLC-style. Other panes' files are visible via their Playlist panel."
  (ignore-errors
    (when *window*
      (let* ((pane *selected-pane*)
             (src  (and pane (pane-source pane))))
        (dotnet:invoke *window* "set_Title" (if src (%basename src) "playa"))))))

(defun %apply-selection ()
  "Mark the selected pane with a frame and show only that pane's transport (hide unfocused ones)."
  (dolist (pn *panes*)
    (let ((sel (eq pn *selected-pane*)))
      (ignore-errors
        (dotnet:invoke (pane-container pn) "set_BorderBrush"
                       (if sel (brush "DodgerBlue") (brush "Transparent"))))
      (ignore-errors
        (dotnet:invoke (pane-strip pn) "set_IsVisible" (and sel t)))))
  (%update-window-title)
  ;; The side panels are shared and always reflect the selected pane: re-render on selection change.
  (%sync-shared-panels))

(defun %sync-shared-panels ()
  "Refresh the shared Playlist/Recent panels to mirror the newly selected pane."
  (let ((pane *selected-pane*))
    (when (and pane *pl-panel*)
      (when (ignore-errors (dotnet:invoke *pl-panel* "get_IsVisible"))
        (setf (pane-pl-cursor pane)
              (max 0 (min (pane-pl-cursor pane) (max 0 (1- (length (pane-playlist pane)))))))
        (%sync-pl-buttons pane)
        (%kick-durations pane)
        (%refresh-playlist pane)
        (%pl-bring-into-view pane))
      (when (ignore-errors (dotnet:invoke *recent-panel* "get_IsVisible"))
        (%refresh-recent-list pane)
        (%recent-bring-into-view pane)))))

;;; --- Tree -> Avalonia control ----------------------------------------
(defun %make-splitter (cols)
  "GridSplitter that serves as the boundary between panes and for resizing."
  (let ((gs (dotnet:new "Avalonia.Controls.GridSplitter")))
    (dotnet:invoke gs "set_ResizeDirection"
                   (dotnet:static "Avalonia.Controls.GridResizeDirection" (if cols "Columns" "Rows")))
    (dotnet:invoke gs "set_Background" (brush "DimGray"))
    (if cols (dotnet:invoke gs "set_Width" 3d0) (dotnet:invoke gs "set_Height" 3d0))
    gs))

(defun %build-control (node)
  "Build an Avalonia control from tree node. Split->Grid (rows/cols, splitter between children), Leaf->the pane's Border."
  (if (%split-p node)
      (let* ((cols (eq (cadr node) :cols))
             (children (cddr node))
             (n (length children))
             (grid (dotnet:new "Avalonia.Controls.Grid"))
             (defs (if cols (dotnet:invoke grid "get_ColumnDefinitions")
                            (dotnet:invoke grid "get_RowDefinitions")))
             (kids (dotnet:invoke grid "get_Children"))
             (auto (dotnet:static "Avalonia.Controls.GridLength" "Auto")))
        (loop for c in children for i from 0
              for slot = (* 2 i) do
          (dotnet:invoke defs "Add" (dotnet:new (if cols "Avalonia.Controls.ColumnDefinition"
                                                         "Avalonia.Controls.RowDefinition")))
          (let ((ctrl (%build-control c)))
            (dotnet:static "Avalonia.Controls.Grid" "SetRow"    ctrl (if cols 0 slot))
            (dotnet:static "Avalonia.Controls.Grid" "SetColumn" ctrl (if cols slot 0))
            (dotnet:invoke kids "Add" ctrl))
          (when (< i (1- n))
            (let ((sd (dotnet:new (if cols "Avalonia.Controls.ColumnDefinition"
                                           "Avalonia.Controls.RowDefinition")))
                  (gs (%make-splitter cols))
                  (ss (1+ slot)))
              (if cols (dotnet:invoke sd "set_Width" auto) (dotnet:invoke sd "set_Height" auto))
              (dotnet:invoke defs "Add" sd)
              (dotnet:static "Avalonia.Controls.Grid" "SetRow"    gs (if cols 0 ss))
              (dotnet:static "Avalonia.Controls.Grid" "SetColumn" gs (if cols ss 0))
              (dotnet:invoke kids "Add" gs))))
        grid)
      (pane-container node)))   ; Leaf = the pane's Border

(defun %detach (c)
  "Detach control c from its current parent (the Grid's Children, or the Border's Child)."
  (ignore-errors
    (let ((p (dotnet:invoke c "get_Parent")))
      (when p
        (handler-case (dotnet:invoke (dotnet:invoke p "get_Children") "Remove" c)
          (error () (ignore-errors (dotnet:invoke p "set_Child" nil))))))))

(defun %rebuild ()
  "Rebuild the control from *root* and put it into host. The playing video surface is paused -> reshuffled -> resumed."
  (setf *panes* (%leaves *root*))
  (let ((paused '()))
    (dolist (pn *panes*)
      (when (ignore-errors (dotnet:invoke (pane-media-player pn) "get_IsPlaying"))
        (ignore-errors (dotnet:invoke (pane-media-player pn) "SetPause" t))
        (push pn paused)))
    (dolist (pn *panes*) (%detach (pane-container pn)))
    (dotnet:invoke *host* "set_Child" (%build-control *root*))
    (%apply-selection)
    ;; Resume once the reshuffle has settled, and refresh pane rects for drag&drop (after layout settles).
    (%ui-post (lambda ()
                (dolist (pn paused)
                  (ignore-errors (dotnet:invoke (pane-media-player pn) "SetPause" nil)))
                (%push-pane-rects)))))

;;; --- Split / close / move commands -------------------------------------
(defparameter *max-split* 8
  "Upper bound for a counted split (3s etc.); every pane owns a libvlc player, so a typo like 30s must not fan out.")

(defun %split-add (orient)
  "Replace the selected pane with Split{orient, [selected, new(empty)...]}.
   The numeric prefix is the total number of panes (default 2, capped at *max-split*; <2 does nothing)."
  (let ((n (min (or (%take-count) 2) *max-split*)))
    (when (>= n 2)
      (let ((new (loop repeat (1- n) collect (make-player-pane))))
        (setf *root* (%replace-leaf *root* *selected-pane*
                                    (list* :split orient *selected-pane* new)))
        (%rebuild)))))

(defun cmd-split-right () (%split-add :cols))   ; Split left/right
(defun cmd-split-down  () (%split-add :rows))   ; Split top/bottom

(defun cmd-close-pane ()
  "Close the selected pane (only when there are two or more)."
  (when (cdr (%leaves *root*))
    (let ((old *selected-pane*))
      (setf *selected-pane* (%next-pane)
            *root* (%remove-leaf *root* old))
      (%rebuild)
      (pane-dispose old))))

(defun cmd-other-pane ()
  "Select the next pane."
  (when (cdr (%leaves *root*))
    (setf *selected-pane* (%next-pane))
    (%apply-selection)))

(defun cmd-prev-pane ()
  "Select the previous pane."
  (when (cdr (%leaves *root*))
    (setf *selected-pane* (%prev-pane-leaf))
    (%apply-selection)))

;;; --- Swap two panes' positions (drag&drop / directional keys) ----------------
(defun %swap-leaves (node a b)
  "Return node with leaves a and b exchanged in place (identity-based)."
  (cond ((eq node a) b)
        ((eq node b) a)
        ((%split-p node)
         (list* :split (cadr node) (mapcar (lambda (c) (%swap-leaves c a b)) (cddr node))))
        (t node)))

(defun %swap-panes (a b)
  "Exchange the positions of panes a and b in the split tree. Selection stays on a."
  (when (and a b (not (eq a b)))
    (setf *root* (%swap-leaves *root* a b))
    (%rebuild)))

(defun %pane-screen-rect (pane)
  "Screen rectangle of pane's container in physical px: (values left top right bottom). nil on failure.
   PointToScreen is an extension method (Avalonia.VisualExtensions), so it must be called statically."
  (ignore-errors
    (let* ((c (pane-container pane))
           (b (dotnet:invoke c "get_Bounds"))
           (w (dotnet:invoke b "get_Width"))
           (h (dotnet:invoke b "get_Height"))
           (tl (dotnet:static "Avalonia.VisualExtensions" "PointToScreen" c (dotnet:new "Avalonia.Point" 0d0 0d0)))
           (br (dotnet:static "Avalonia.VisualExtensions" "PointToScreen" c (dotnet:new "Avalonia.Point" w h))))
      (values (dotnet:invoke tl "get_X") (dotnet:invoke tl "get_Y")
              (dotnet:invoke br "get_X") (dotnet:invoke br "get_Y")))))

(defun %pane-rects ()
  "List of (pane left top right bottom) for all panes (screen px). Skips panes whose rect can't be read."
  (loop for p in *panes*
        for r = (multiple-value-list (%pane-screen-rect p))
        when (first r) collect (cons p r)))

(defun %pane-at-point (x y &optional (rects (%pane-rects)))
  "The pane whose screen rectangle contains point (x y), or nil."
  (loop for (p l tp r b) in rects
        when (and (>= x l) (< x r) (>= y tp) (< y b)) return p))

(defun %neighbor-pane (pane dir)
  "Nearest pane in screen direction dir (:left :right :up :down), or nil.
   Requires overlap on the perpendicular axis; ties broken by center distance."
  (let* ((rs (%pane-rects))
         (me (assoc pane rs)))
    (when me
      (destructuring-bind (mp ml mt mr mb) me
        (declare (ignore mp))
        (let ((mcx (/ (+ ml mr) 2)) (mcy (/ (+ mt mb) 2))
              (best nil) (bestd nil))
          (dolist (e rs best)
            (destructuring-bind (p l tp r b) e
              (unless (eq p pane)
                (let* ((cx (/ (+ l r) 2)) (cy (/ (+ tp b) 2))
                       (hov (and (< l mr) (> r ml)))   ; overlap on the horizontal axis
                       (vov (and (< tp mb) (> b mt)))  ; overlap on the vertical axis
                       (ok (ecase dir
                             (:left  (and (< cx mcx) vov))
                             (:right (and (> cx mcx) vov))
                             (:up    (and (< cy mcy) hov))
                             (:down  (and (> cy mcy) hov))))
                       (d (ecase dir
                            ((:left :right) (abs (- cx mcx)))
                            ((:up :down)    (abs (- cy mcy))))))
                  (when (and ok (or (null bestd) (< d bestd)))
                    (setf best p bestd d)))))))))))

(defun %swap-dir (pane dir)
  "Swap pane with its nearest neighbor in direction dir."
  (let ((n (%neighbor-pane pane dir)))
    (when n (%swap-panes pane n))))

;;; --- Drag&drop pane swap (Windows: driven by the native low-level mouse hook) -------------
(defun %push-pane-rects ()
  "Publish each pane's screen rectangle (index = position in *panes*) to the native hook,
   so it can resolve the dragged-over / dropped-on pane by coordinate."
  ;; macOS resolves the dragged-over pane from Avalonia pointer coordinates directly (see
  ;; %setup-macos-pane-drag), so it needs no rects pushed to a native hook.
  (let ((cls (cond ((%windows-p)   "Playa.NativeVideoInput")
                   ((%linux-x11-p) "Playa.NativeVideoInputLinux")
                   (t nil))))
    (when cls
      (ignore-errors
        (dotnet:static cls "BeginPaneRects")
        (loop for p in *panes* for i from 0
              for r = (multiple-value-list (%pane-screen-rect p))
              when (first r)
                do (destructuring-bind (l tp rr b) r
                     (dotnet:static cls "AddPaneRect"
                                    i (round l) (round tp) (round rr) (round b))))
        (dotnet:static cls "CommitPaneRects")))))

(defun %pane-drag-highlight (idx)
  "Highlight the drop-target pane (index idx) during a drag; idx<0 restores normal selection."
  (if (< idx 0)
      (%apply-selection)
      (%pane-borders (nth idx *panes*))))

(defun %pane-borders (target)
  "Frame TARGET in orange and the selection in blue. Unlike %apply-selection this does not
   re-render the shared panels, so it is safe while a Playlist row is being dragged."
  (dolist (p *panes*)
    (ignore-errors
      (dotnet:invoke (pane-container p) "set_BorderBrush"
                     (cond ((eq p target)         (brush "Orange"))
                           ((eq p *selected-pane*) (brush "DodgerBlue"))
                           (t                       (brush "Transparent")))))))

(defun %pane-drop (from to)
  "Swap the dragged pane (index from) with the drop target (index to). Selection follows the dragged pane."
  (let ((a (nth from *panes*)) (b (nth to *panes*)))
    (when (and a b (not (eq a b)))
      (setf *selected-pane* a)
      (%swap-panes a b))
    (%apply-selection)))

(defun %setup-pane-drag ()
  "Register the native drag handlers once (Windows and Linux/X11)."
  (let ((over-h (dotnet:make-delegate "System.Action`1[[System.Int32, System.Private.CoreLib]]"
                  (lambda (idx) (%ui-post (lambda () (%pane-drag-highlight idx))))))
        (drop-h (dotnet:make-delegate "System.Action`2[[System.Int32, System.Private.CoreLib],[System.Int32, System.Private.CoreLib]]"
                  (lambda (from to) (%ui-post (lambda () (%pane-drop from to)))))))
    ;; macOS uses Avalonia pointer events per pane instead (see %setup-macos-pane-drag).
    (when (%windows-p)
      (ignore-errors (dotnet:static "Playa.NativeVideoInput" "SetDragHandlers" over-h drop-h)))
    (when (%linux-x11-p)
      (ignore-errors (dotnet:static "Playa.NativeVideoInputLinux" "SetDragHandlers" over-h drop-h)))))

;;; macOS pane-swap drag via Avalonia pointer events (no CGEventTap). Each pane's border gets
;;; Tunnel PointerPressed/Moved/Released (Tunnel so events fire even over the libvlc NSView). We
;;; track press -> move(threshold) -> release and resolve the pane under the pointer from its screen
;;; coordinates (%pane-at-point), driving the same %pane-drag-highlight / %pane-drop as the native path.
(defvar *mac-drag-from* nil "Pane where a macOS pane-drag started, or nil.")
(defvar *mac-drag-x* 0) (defvar *mac-drag-y* 0)
(defvar *mac-dragging* nil)
(defvar *mac-drag-over* -1)
(defparameter *mac-drag-threshold* 6)

(defun %pointer-screen-xy (e border)
  "Screen (physical px) coordinates of PointerEventArgs e, via the pane's border."
  (let* ((p  (dotnet:invoke e "GetPosition" border))
         (sp (dotnet:static "Avalonia.VisualExtensions" "PointToScreen" border p)))
    (values (dotnet:invoke sp "get_X") (dotnet:invoke sp "get_Y"))))

(defun %setup-macos-pane-drag (pane border)
  "Wire Avalonia pointer events on PANE's border to drive pane-swap dragging (macOS)."
  (%add-pointer-handler border "PointerPressedEvent" "Avalonia.Input.PointerPressedEventArgs"
    (lambda (s e) (declare (ignore s))
      (when (ignore-errors (dotnet:invoke (dotnet:invoke (dotnet:invoke e "GetCurrentPoint" border)
                                                         "get_Properties") "get_IsLeftButtonPressed"))
        (multiple-value-bind (x y) (%pointer-screen-xy e border)
          (setf *mac-drag-from* pane *mac-drag-x* x *mac-drag-y* y
                *mac-dragging* nil *mac-drag-over* -1)))))
  (%add-pointer-handler border "PointerMovedEvent" "Avalonia.Input.PointerEventArgs"
    (lambda (s e) (declare (ignore s))
      (when *mac-drag-from*
        (multiple-value-bind (x y) (%pointer-screen-xy e border)
          (unless *mac-dragging*
            (when (or (> (abs (- x *mac-drag-x*)) *mac-drag-threshold*)
                      (> (abs (- y *mac-drag-y*)) *mac-drag-threshold*))
              (setf *mac-dragging* t)))
          (when *mac-dragging*
            (let* ((tgt (%pane-at-point x y))
                   (idx (if tgt (position tgt *panes*) -1)))
              (unless (eql idx *mac-drag-over*)
                (setf *mac-drag-over* idx)
                (%pane-drag-highlight (or idx -1)))))))))
  (%add-pointer-handler border "PointerReleasedEvent" "Avalonia.Input.PointerReleasedEventArgs"
    (lambda (s e) (declare (ignore s))
      (when (and *mac-drag-from* *mac-dragging*)
        (multiple-value-bind (x y) (%pointer-screen-xy e border)
          (let* ((from (position *mac-drag-from* *panes*))
                 (tgt  (%pane-at-point x y))
                 (to   (and tgt (position tgt *panes*))))
            (%pane-drag-highlight -1)
            (when (and from to (/= from to)) (%pane-drop from to)))))
      (setf *mac-drag-from* nil *mac-dragging* nil *mac-drag-over* -1))))

;;;; meta.lisp — per-file metadata keyed by content identity (survives rename/move).
;;;;
;;;; Identity = Playa.FileId (OpenSubtitles-style: size + head/tail 64KB hash), so the
;;;; same file keeps its metadata when renamed or moved. One sidecar file per id under
;;;; <ApplicationData>/playa/meta/<id>.lisp, same readable-sexp style as recent.lisp.
;;;;
;;;; Plist schema (times are libvlc milliseconds):
;;;;   (:size N :paths ("/last/seen/path" ...)
;;;;    :scenes ((:pos 754200 :end nil :label "OP") ...))   ; :end nil = point, non-nil = range
(in-package :playa)

(defvar *file-id-cache* (make-hash-table :test 'equal) "path -> content id (session cache).")
(defvar *meta-cache*    (make-hash-table :test 'equal) "id -> metadata plist (write-through).")

(defun %file-id (path)
  "Content id of PATH (\"\" and nil never cached). nil if unreadable."
  (when (and path (plusp (length path)))
    (or (gethash path *file-id-cache*)
        (let ((id (ignore-errors (dotnet:static "Playa.FileId" "Compute" path))))
          (when (and id (plusp (length id)))
            (setf (gethash path *file-id-cache*) id))))))

(defun %meta-path (id)
  (concatenate 'string
               (dotnet:static "System.Environment" "GetFolderPath"
                              (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
               "/playa/meta/" id ".lisp"))

(defun %meta-load (id)
  "Metadata plist for ID (cached). Missing file = nil."
  (multiple-value-bind (cached hit) (gethash id *meta-cache*)
    (if hit cached
        (setf (gethash id *meta-cache*)
              (ignore-errors
                (let ((path (%meta-path id)))
                  (when (%file-exists path)
                    (let ((d (with-open-file (s path) (read s nil nil))))
                      (when (listp d) d)))))))))

(defun %meta-save (id plist)
  (setf (gethash id *meta-cache*) plist)
  (ignore-errors
    (let ((path (%meta-path id)))
      (dotnet:static "System.IO.Directory" "CreateDirectory"
                     (dotnet:static "System.IO.Path" "GetDirectoryName" path))
      (with-open-file (s path :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write plist :stream s :readably t))))
  plist)

(defun file-meta (path)
  "Metadata plist of the file at PATH (nil if none yet / unreadable file)."
  (let ((id (%file-id path))) (and id (%meta-load id))))

(defun file-meta-put (path key value)
  "Set KEY to VALUE in PATH's metadata and persist. Also refreshes :size/:paths bookkeeping."
  (let ((id (%file-id path)))
    (when id
      (let ((m (copy-list (%meta-load id))))
        (setf (getf m key) value)
        ;; Remember where we last saw this content (debugging / future orphan cleanup).
        (let ((paths (getf m :paths)))
          (unless (member path paths :test #'string=)
            (setf (getf m :paths) (cons path (subseq paths 0 (min 4 (length paths)))))))
        (%meta-save id m)))))

;;; --- Scenes ------------------------------------------------------
;;; A scene is (:pos ms :end ms-or-nil :label string-or-nil), kept sorted by :pos.

(defun %scenes (path) (getf (file-meta path) :scenes))

(defun %scene-put (path scenes)
  (file-meta-put path :scenes (sort (copy-list scenes) #'< :key (lambda (sc) (getf sc :pos)))))

(defun %pane-time (pane)
  "Current playback position in ms, nil when nothing sensible is playing."
  (let ((tm (ignore-errors (dotnet:invoke (pane-media-player pane) "get_Time"))))
    (and tm (>= tm 0) (pane-source pane) tm)))

(defun %scene-index (scenes ms)
  "Position of MS in SCENES: values (index-of-nearest index-of-next index-of-prev)."
  (let ((nearest nil) (next nil) (prev nil) (best most-positive-fixnum))
    (loop for sc in scenes for i from 0
          for pos = (getf sc :pos)
          do (let ((d (abs (- pos ms))))
               (when (< d best) (setf best d nearest i))
               ;; 1.5s slack so repeated "next" hops over the scene we just jumped to.
               (when (and (> pos (+ ms 1500)) (null next)) (setf next i))
               (when (< pos (- ms 1500)) (setf prev i))))
    (values nearest next prev)))

(defun %scene-osd (pane text sc)
  (%pane-osd pane (format nil "~a ~a~@[-~a~]~@[ ~a~]" text
                          (%fmt-ms (getf sc :pos))
                          (and (getf sc :end) (%fmt-ms (getf sc :end)))
                          (getf sc :label))))

(defun %scene-mark (pane)
  "Add a point scene at the current position."
  (let ((tm (%pane-time pane)))
    (when tm
      (let ((sc (list :pos tm :end nil :label nil)))
        (%scene-put (pane-source pane) (cons sc (%scenes (pane-source pane))))
        (%scene-osd pane (format nil "Scene ✚ (~d)" (length (%scenes (pane-source pane)))) sc)))))

(defun %scene-mark-range (pane)
  "Range marking: first press remembers the start, second press stores the range scene."
  (let ((tm (%pane-time pane)))
    (when tm
      (let ((start (pane-scene-start pane)))
        (cond
          ((or (null start) (<= tm start))
           (setf (pane-scene-start pane) tm)
           (%pane-osd pane (format nil "Scene range from ~a …" (%fmt-ms tm))))
          (t
           (setf (pane-scene-start pane) nil)
           (let ((sc (list :pos start :end tm :label nil)))
             (%scene-put (pane-source pane) (cons sc (%scenes (pane-source pane))))
             (%scene-osd pane "Scene ✚" sc))))))))

(defun %scene-jump (pane which)
  "Jump to a scene. WHICH = :next / :prev / an integer (1-based index)."
  (let* ((path (pane-source pane))
         (scenes (%scenes path))
         (tm (%pane-time pane)))
    (when (and scenes tm)
      (multiple-value-bind (nearest next prev) (%scene-index scenes tm)
        (declare (ignore nearest))
        (let* ((i (case which
                    (:next next)
                    (:prev prev)
                    (t (and (integerp which) (<= 1 which (length scenes)) (1- which)))))
               (sc (and i (nth i scenes))))
          (when sc
            (%pane-seek-ms pane (getf sc :pos))
            (%scene-osd pane (format nil "Scene ~d/~d ▸" (1+ i) (length scenes)) sc)))))))

(defun %scene-remove-nearest (pane)
  "Delete the scene closest to the current position."
  (let* ((path (pane-source pane))
         (scenes (%scenes path))
         (tm (%pane-time pane)))
    (when (and scenes tm)
      (multiple-value-bind (nearest) (%scene-index scenes tm)
        (let ((sc (nth nearest scenes)))
          (%scene-put path (remove sc scenes))
          (%scene-osd pane "Scene ✖" sc))))))

;;;; dnd.lisp — Generic drag & drop helpers for Avalonia 12 (derived from paalam dnd.lisp).
;;;;
;;;; Avalonia 12's DnD uses IDataTransfer + DataFormat. For RoutedEvent, read the
;;;; static fields of DragDrop (DropEvent etc.) and pass an EventHandler<DragEventArgs> to AddHandler.
(in-package :playa)

(defun %dnd-has-files (e)
  "Whether DragEventArgs e contains files."
  (handler-case
      (let ((dt (dotnet:invoke e "get_DataTransfer")))
        (and dt
             (dotnet:static "Avalonia.Input.DataTransferExtensions" "Contains"
                            dt (dotnet:static "Avalonia.Input.DataFormat" "get_File"))
             t))
    (error (err) (log-err "dnd-has-files" err) nil)))

(defun %dnd-paths (e)
  "Extract the list of dropped local paths from DragEventArgs e."
  (handler-case
      (let ((dt (dotnet:invoke e "get_DataTransfer"))
            (paths '()))
        (when dt
          (let ((files (dotnet:static "Avalonia.Input.DataTransferExtensions" "TryGetFiles" dt)))
            (when files
              (let ((en (dotnet:invoke files "GetEnumerator")))
                (loop while (dotnet:invoke en "MoveNext")
                      do (let* ((item (dotnet:invoke en "get_Current"))
                                (p (and item (dotnet:static
                                              "Avalonia.Platform.Storage.StorageProviderExtensions"
                                              "TryGetLocalPath" item))))
                           (when (and p (> (length p) 0)) (push p paths))))))))
        (nreverse paths))
    (error (err) (log-err "dnd-paths" err) nil)))

(defun %dnd-add-handler (target event-name handler)
  "Subscribe handler=(lambda (sender args)) to target's DragDrop static RoutedEvent.
A constructed generic delegate type must fully qualify its type arguments as [[Type, Assembly]]."
  (dotnet:invoke target "AddHandler"
                 (dotnet:static "Avalonia.Input.DragDrop" event-name)
                 (dotnet:make-delegate
                  "System.EventHandler`1[[Avalonia.Input.DragEventArgs, Avalonia.Base]]"
                  handler)
                 "Direct, Bubble"
                 t))

(defun %add-pointer-handler (target event-name arg-type handler)
  "Subscribe handler to target's InputElement RoutedEvent (PointerPressedEvent etc.).
handledEventsToo=t, so it is still received even after a Slider etc. has marked it Handled."
  ;; Tunnel only (received first, parent->child). With \"Tunnel, Bubble\" a single input fires twice
  ;; (e.g. one press of s runs split twice, producing a 3-way split).
  (dotnet:invoke target "AddHandler"
                 (dotnet:static "Avalonia.Input.InputElement" event-name)
                 (dotnet:make-delegate
                  (format nil "System.EventHandler`1[[~a, Avalonia.Base]]" arg-type)
                  handler)
                 "Tunnel"
                 t))

(defun %dnd-set-effect (e has)
  (dotnet:invoke e "set_DragEffects"
                 (dotnet:static "Avalonia.Input.DragDropEffects" (if has "Copy" "None"))))

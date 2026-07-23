;;;; assoc.lisp — Windows file association (per-user HKCU, no admin rights needed).
;;;;
;;;; Split out of app.lisp: this is the one place that touches the registry, it is
;;;; Windows-only, and it is driven entirely from the Settings window's third tab.
(in-package :playa)

(defparameter *progid* "Playa.Document")

(defun %reg-set (path name value)
  (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
         (k  (dotnet:invoke cu "CreateSubKey" path)))
    (unwind-protect (dotnet:invoke k "SetValue" name value)
      (ignore-errors (dotnet:invoke k "Close")))))

(defun %assoc-key (ext) (format nil "Software\\Classes\\.~a\\OpenWithProgids" ext))

(defun %ensure-progid ()
  (let ((exe (dotnet:static "System.Environment" "ProcessPath")))
    (%reg-set (format nil "Software\\Classes\\~a" *progid*) "" "playa media")
    (%reg-set (format nil "Software\\Classes\\~a\\DefaultIcon" *progid*) "" (format nil "~a,0" exe))
    (%reg-set (format nil "Software\\Classes\\~a\\shell\\open\\command" *progid*) ""
              (format nil "\"~a\" \"%1\"" exe))))

(defun %assoc-registered-p (ext)
  "Whether EXT is currently associated with playa (*progid*)."
  (ignore-errors
    (dotnet:load-assembly "Microsoft.Win32.Registry")
    (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
           (k  (dotnet:invoke cu "OpenSubKey" (%assoc-key ext))))
      (when k
        (unwind-protect (not (null (dotnet:invoke k "GetValue" *progid*)))
          (ignore-errors (dotnet:invoke k "Close")))))))

(defun %assoc-register (&optional (exts *media-exts*))
  "Register EXTS into playa's OpenWithProgids (per-user). Does nothing if empty."
  (ignore-errors (dotnet:load-assembly "Microsoft.Win32.Registry"))
  (handler-case
      (when exts
        (%ensure-progid)
        (dolist (ext exts) (%reg-set (%assoc-key ext) *progid* "")))
    (error (e) (log-err "assoc-register" e))))

(defun %assoc-unregister (&optional (exts *media-exts*))
  "Unregister playa's association for EXTS."
  (ignore-errors (dotnet:load-assembly "Microsoft.Win32.Registry"))
  (dolist (ext exts)
    (ignore-errors
      (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
             (k  (dotnet:invoke cu "OpenSubKey" (%assoc-key ext) t)))   ; writable
        (when k
          (unwind-protect (ignore-errors (dotnet:invoke k "DeleteValue" *progid* nil))
            (ignore-errors (dotnet:invoke k "Close"))))))))

(defun %open-default-apps ()
  (ignore-errors
    (let ((psi (dotnet:new "System.Diagnostics.ProcessStartInfo")))
      (dotnet:invoke psi "set_FileName" "ms-settings:defaultapps")
      (dotnet:invoke psi "set_UseShellExecute" t)
      (dotnet:static "System.Diagnostics.Process" "Start" psi))))

;;; e2e.el --- Type into a document and check the preview shows it  -*- lexical-binding: t; -*-

;; emacs --batch -l test/e2e.el, with flashtex-host and flashtex-viewer on
;; PATH and a Wayland compositor (a headless one will do) to show the viewer.
;; Exits with 1 when no edit reached the screen or the viewer failed.

(require 'cl-lib)
(defconst e2e-root (file-name-directory (directory-file-name (file-name-directory load-file-name))))
(load (expand-file-name "flashtex.el" e2e-root) nil t)

(defun e2e-wait (secs)
  (let ((end (+ (float-time) secs)))
    (while (< (float-time) end) (accept-process-output nil 0.02))))

(defun e2e-wait-for (pred secs)
  (let ((end (+ (float-time) secs)))
    (while (and (not (funcall pred)) (< (float-time) end)) (accept-process-output nil 0.05))
    (funcall pred)))

(let* ((dir (make-temp-file "flashtex-e2e-" t))
       (file (expand-file-name "main.tex" dir))
       ok)
  (copy-file (expand-file-name "test/sample/main.tex" e2e-root) file)
  (with-current-buffer (find-file-noselect file)
    (flashtex-mode 1)
    (let ((s flashtex--session))
      (unless (e2e-wait-for (lambda () (> (flashtex--session-count s) 0)) 120)
        (message "FAIL: the first compile gave no pages:\n%s"
                 (with-current-buffer "*flashtex-host*" (buffer-string)))
        (kill-emacs 1))
      (e2e-wait 2)
      (with-current-buffer "*flashtex-stats*" (erase-buffer))
      (goto-char (point-min))
      (search-forward "Edit here:")
      (dotimes (k 6)
        (insert (if (= (% k 3) 2) " " "x"))
        (e2e-wait 0.8))
      (let* ((stats (with-current-buffer "*flashtex-stats*" (buffer-string)))
             (shown (cl-loop for line in (cdr (split-string stats "\n" t))
                             count (string-match-p "\\`[ \t]*[0-9]" line)))
             (errors (with-current-buffer " *flashtex-viewer-errors*" (buffer-string))))
        (message "%s%s pages; %d of 6 edits reached the screen" stats
                 (flashtex--session-count s) shown)
        (when (string-match-p "Traceback" errors)
          (message "FAIL: the viewer reported errors:\n%s" errors))
        (setq ok (and (>= shown 3) (not (string-match-p "Traceback" errors))))))
    (set-buffer-modified-p nil)
    (kill-buffer))
  (delete-directory dir t)
  (message (if ok "PASS" "FAIL"))
  (kill-emacs (if ok 0 1)))

;;; flashtex.el --- Live pdfLaTeX preview through a FlashTeX engine host  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Valentin Boettcher

;; Author: Valentin Boettcher
;; URL: https://github.com/vale981/flashtex.el
;; Package-Requires: ((emacs "30.1"))
;; Version: 0.2.0
;; Keywords: tex
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; License:

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.
;;
;; This program is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;; General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `flashtex-mode' sends the edits of a LaTeX document to a resident
;; `flashtex-host' (display-list-v3 protocol), which re-typesets only the
;; pages an edit touches.  The host's page frames go on to the native viewer
;; (`flashtex-viewer'), which draws a re-typeset page from its display list
;; as soon as it arrives, without waiting for the compile's PDF.  The
;; viewer takes its keys and colours from the user's zathurarc and its
;; own ~/.config/flashtex/viewerrc, and searches the text with / and ?.
;; The frames' source spans give forward and inverse search, and let
;; `flashtex-preview-mode' show the formulas, figures or the whole of a
;; buffer typeset in place.
;;
;; The host writes the buffers it is sent to disk before compiling, so it
;; works on a private copy of the project directory, never on the original.
;; That copy holds an empty `flashtex-preview.tex', so a document can tell
;; it is being previewed: \IfFileExists{flashtex-preview.tex}{...}{...}.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'compile)
(require 'seq)
(require 'url)
(require 'subr-x)
(require 'transient)

(defgroup flashtex nil
  "Live pdfLaTeX preview through FlashTeX."
  :group 'tex)

(defcustom flashtex-host-program "flashtex-host"
  "The FlashTeX engine host executable."
  :type 'string)

(defcustom flashtex-viewer-program "flashtex-viewer"
  "The viewer executable."
  :type 'string)

(defcustom flashtex-delay 0
  "Seconds to wait after a change before compiling."
  :type 'number)

(defcustom flashtex-follow-edits t
  "Whether the preview follows point in the buffer last edited."
  :type 'boolean)

(defcustom flashtex-external-tools "auto"
  "Whether the host runs bibtex, biber and makeindex when needed.
Either \"auto\" or \"off\"."
  :type '(choice (const "auto") (const "off")))

(defcustom flashtex-crop 'off
  "How the viewer cuts pages.
Not at all (`off'), to the ink of all pages (`margins'), or to their text
without page heads, feet and margin notes (`body').  The viewer's `c' key
cycles through these."
  :type '(choice (const off) (const margins) (const body)))

(defcustom flashtex-tikz-externalize nil
  "Whether `\\tikzexternalize' works in the preview.
Externalizing needs shell escape, which the preview does not allow, so by
default the preview typesets TikZ pictures in place."
  :type 'boolean)

(defcustom flashtex-excluded-directories '(".git" ".jj" "node_modules" "auto")
  "Directory names left out of the project copy."
  :type '(repeat string))

(cl-defstruct (flashtex--session (:constructor flashtex--session-create)
                                 (:copier nil))
  main project dir mirror output socket host conn input
  ready pending timer (id 0) edits
  (resources (make-hash-table :test #'equal)) receiving
  (page 0) (count 0) pdf
  diagnostics (errors 0) status viewer (viewer-output "")
  (pages (make-hash-table)) (files (make-hash-table)) (spans (make-hash-table))
  last-buffer watches
  ;; The process drawing the previews in the buffers, and the overlays
  ;; waiting for its images, by request id.
  renderer (renderer-output "") (renders (make-hash-table)) (render-id 0)
  ;; The first change not yet compiled, the one the running compile carries,
  ;; and the latest measure of it reaching the screen: (ms . render ms).
  key-time compile-key-time shown
  ;; The newest compile while it runs (its id), the furthest page it has
  ;; sent, and the page a held change waits for it to send.
  running (reached -1) hold-page)

(declare-function TeX-master-file "ext:tex")
(declare-function file-notify-add-watch "filenotify" (file flags callback))
(declare-function file-notify-rm-watch "filenotify" (descriptor))
(declare-function font-info "font.c" (name &optional frame))

(defvar flashtex--sessions (make-hash-table :test #'equal)
  "Running sessions, keyed by absolute main file name.")

(defvar-local flashtex--session nil
  "The session this buffer belongs to.")

(defvar-local flashtex--tick nil
  "The buffer's modification tick that the host has, once sent edits apply.
Nil when the host needs the whole buffer.")

(defvar-local flashtex--before nil
  "Start and text of the region a pending change replaces.")

;;;; Project copy

(defun flashtex--copy-tree (from to output)
  "Copy directory FROM to TO, creating the same subdirectories in OUTPUT."
  (make-directory to t)
  (make-directory output t)
  (dolist (file (directory-files from t directory-files-no-dot-files-regexp t))
    (let ((name (file-name-nondirectory file)))
      (cond ((member name flashtex-excluded-directories))
            ((file-directory-p file)
             (unless (file-symlink-p file)
               (flashtex--copy-tree file (expand-file-name name to)
                                    (expand-file-name name output))))
            ((file-regular-p file)
             (copy-file file (expand-file-name name to) t t))))))

(defconst flashtex--ignored-files
  (concat "\\`\\.#\\|~\\'\\|\\`#.*#\\'\\|\\."
          (regexp-opt '("aux" "log" "fls" "fdb_latexmk" "synctex.gz" "blg" "bcf" "run.xml"
                        "toc" "lof" "lot" "out" "nav" "snm" "idx" "ilg" "xdv"))
          "\\'")
  "Files whose changes on disk the preview does not follow: those of
builds and editors.")

(defun flashtex--watch (s dir)
  "Follow the changes of the files in DIR, a project directory of S, and
in its subdirectories, unless a buffer of S visits them."
  (when (require 'filenotify nil t)
    (with-demoted-errors "FlashTeX: cannot watch the project: %S"
      (push (file-notify-add-watch dir '(change)
                                   (lambda (event) (flashtex--file-changed s event)))
            (flashtex--session-watches s))
      (dolist (sub (directory-files dir t directory-files-no-dot-files-regexp t))
        (when (and (file-directory-p sub) (not (file-symlink-p sub))
                   (not (member (file-name-nondirectory sub) flashtex-excluded-directories)))
          (flashtex--watch s sub))))))

(defun flashtex--file-changed (s event)
  "Copy the file of the file notification EVENT of S to the project copy.
Files that buffers of S visit get there from the buffer instead."
  (pcase-let* ((`(,_ ,action ,file . ,rest) event)
               (file (if (eq action 'renamed) (car rest) file))
               (rel (and (memq action '(created changed renamed attribute-changed))
                         (gethash (flashtex--session-main s) flashtex--sessions)
                         (flashtex--relative s file))))
    (when-let* ((rel)
                ((not (string-match-p flashtex--ignored-files (file-name-nondirectory file))))
                ((not (member (file-name-nondirectory file) flashtex-excluded-directories)))
                ((not (when-let* ((buf (find-buffer-visiting file)))
                        (eq (buffer-local-value 'flashtex--session buf) s)))))
      (let ((copy (expand-file-name rel (flashtex--session-mirror s))))
        (cond ((and (file-directory-p file) (not (file-symlink-p file)))
               (when (eq action 'created)
                 (flashtex--copy-tree file copy (expand-file-name rel (flashtex--session-output s)))
                 (flashtex--watch s file)
                 (flashtex--schedule s)))
              ((file-regular-p file)
               (with-demoted-errors "FlashTeX: %S"
                 (copy-file file copy t t)
                 (flashtex--schedule s))))))))

(defun flashtex--relative (s file)
  "FILE relative to the project of S, or nil when outside of it."
  (let ((rel (file-relative-name file (flashtex--session-project s))))
    (unless (string-prefix-p ".." rel) rel)))

(defun flashtex--original (s file)
  "The project file of S that FILE, a name the host reported, stands for."
  (let ((abs (expand-file-name file (flashtex--session-mirror s))))
    (if (string-prefix-p (flashtex--session-mirror s) abs)
        (expand-file-name (substring abs (length (flashtex--session-mirror s)))
                          (flashtex--session-project s))
      abs)))

;;;; Framing

(defun flashtex--u32 (n)
  "N as a little-endian u32 byte string."
  (unibyte-string (logand n 255) (logand (ash n -8) 255)
                  (logand (ash n -16) 255) (logand (ash n -24) 255)))

(defun flashtex--u32-at (pos)
  "The little-endian u32 at POS in the current unibyte buffer."
  (logior (char-after pos) (ash (char-after (+ pos 1)) 8)
          (ash (char-after (+ pos 2)) 16) (ash (char-after (+ pos 3)) 24)))

(defun flashtex--send (s kind object)
  "Send OBJECT as a JSON frame of KIND to the host of S."
  (let ((body (json-serialize object)))
    (process-send-string (flashtex--session-conn s)
                         (concat (flashtex--u32 (1+ (length body)))
                                 (unibyte-string kind) body))))

(defconst flashtex--read-kinds '(#x41 #x42 #x45 #x47 #x48 #x49 #x4A #x4B)
  "The kinds of host frames this client reads.")

(defconst flashtex--viewer-kinds '(#x42 #x43 #x44 #x45 #x46)
  "The kinds of host frames the viewer draws pages from.")

(defun flashtex--u32-of (string i)
  "The little-endian u32 at byte I of the unibyte STRING."
  (logior (aref string i) (ash (aref string (+ i 1)) 8)
          (ash (aref string (+ i 2)) 16) (ash (aref string (+ i 3)) 24)))

(defun flashtex--json (body)
  "Parse the JSON frame BODY."
  (json-parse-string (decode-coding-string body 'utf-8)
                     :object-type 'plist :null-object nil :false-object nil))

(defun flashtex--next-frame (s)
  "Take the next complete frame off the input of S, as (KIND . BODY), or nil.
Frames of kinds this client does not read, such as font programs, come
with an empty body.  Frames the viewer draws from are passed on to it."
  (with-current-buffer (flashtex--session-input s)
    (when (>= (buffer-size) 5)
      (let ((len (flashtex--u32-at (point-min))))
        (when (>= (buffer-size) (+ 4 len))
          (let* ((kind (char-after (+ (point-min) 4)))
                 (end (+ (point-min) 4 len))
                 (frame (cons kind (if (memq kind flashtex--read-kinds)
                                       (buffer-substring-no-properties (+ (point-min) 5) end)
                                     "")))
                 (raw (and (memq kind flashtex--viewer-kinds)
                           (buffer-substring-no-properties (point-min) end))))
            (delete-region (point-min) end)
            (when raw (flashtex--forward-frame s kind raw))
            frame))))))

;;;; Host

(defconst flashtex--marker "flashtex-preview.tex"
  "A file that exists only in the preview's copy of the project.
Documents and packages test for it to change what the preview typesets,
for example to leave out comments that need several passes.")

(defun flashtex--shadow-tikz-external (dir)
  "Make `\\tikzexternalize' do nothing for documents compiled in DIR.
TeX finds this copy of TikZ's `external' library before the installed
one, which it loads; the main file stays as it is, so the engine's restart
points into it stay valid."
  (when-let* (((executable-find "kpsewhich"))
              (real (car (process-lines-ignore-status
                          "kpsewhich" "tikzlibraryexternal.code.tex"))))
    (with-temp-file (expand-file-name "tikzlibraryexternal.code.tex" dir)
      (insert "\\input{" real "}%
\\edef\\flashtexrestorecat{\\catcode`\\noexpand\\@=\\the\\catcode`\\@}%
\\catcode`\\@=11
\\def\\tikzexternalize{\\pgfutil@ifnextchar[\\flashtex@ext@opt\\flashtex@ext@arg}%
\\def\\flashtex@ext@opt[#1]{\\flashtex@ext@arg}%
\\def\\flashtex@ext@arg{\\pgfutil@ifnextchar\\bgroup\\flashtex@ext@gobble\\relax}%
\\def\\flashtex@ext@gobble#1{}%
\\flashtexrestorecat
"))))

(defun flashtex--start (main)
  "Start a session for the document MAIN and return it."
  (let* ((dir (file-name-as-directory (make-temp-file "flashtex-" t)))
         (s (flashtex--session-create
             :main main
             :project (file-name-directory main)
             :dir dir
             :mirror (expand-file-name "project/" dir)
             :output (expand-file-name "output/" dir)
             :socket (expand-file-name "host.sock" dir)
             :input (generate-new-buffer " *flashtex-input*" t))))
    (with-current-buffer (flashtex--session-input s)
      (set-buffer-multibyte nil))
    (flashtex--copy-tree (flashtex--session-project s)
                         (flashtex--session-mirror s)
                         (flashtex--session-output s))
    (unless flashtex-tikz-externalize
      (flashtex--shadow-tikz-external (flashtex--session-mirror s)))
    (write-region "" nil (expand-file-name flashtex--marker (flashtex--session-mirror s)) nil 'silent)
    (flashtex--watch s (flashtex--session-project s))
    (setf (flashtex--session-host s)
          (make-process
           :name "flashtex-host"
           :buffer (with-current-buffer (get-buffer-create "*flashtex-host*")
                     (erase-buffer)
                     (current-buffer))
           :command (list (flashtex--program flashtex-host-program)
                          "--socket" (flashtex--session-socket s)
                          "--once" "--accept-timeout" "60")
           :noquery t
           :filter (lambda (proc output)
                     (with-current-buffer (process-buffer proc)
                       (goto-char (point-max))
                       (insert output)
                       (when (and (not (flashtex--session-conn s))
                                  (save-excursion
                                    (search-backward "listening on" nil t)))
                         (flashtex--connect s))))
           :sentinel (lambda (_proc event)
                       (when (gethash main flashtex--sessions)
                         (message "flashtex-host: %s" (string-trim event))
                         (flashtex--set-status s "host exited")))))
    (puthash main s flashtex--sessions)
    s))

(defun flashtex--connect (s)
  "Connect to the host of S and say hello."
  (setf (flashtex--session-conn s)
        (make-network-process
         :name "flashtex" :family 'local :service (flashtex--session-socket s)
         :coding 'binary :noquery t
         :filter (lambda (_proc output) (flashtex--receive s output))
         :sentinel #'ignore))
  (flashtex--send s 1 '(:protocol "display-list-v3" :version [3 2]
                        :client "flashtex.el")))

(defun flashtex--stop (s)
  "End session S and remove its files."
  (remhash (flashtex--session-main s) flashtex--sessions)
  (when-let* ((timer (flashtex--session-timer s))) (cancel-timer timer))
  (mapc #'file-notify-rm-watch (flashtex--session-watches s))
  (when (process-live-p (flashtex--session-conn s))
    (with-demoted-errors "FlashTeX: closing the connection: %S"
      (flashtex--send s 4 (make-hash-table)))
    (delete-process (flashtex--session-conn s)))
  (when (process-live-p (flashtex--session-host s))
    (delete-process (flashtex--session-host s)))
  (kill-buffer (flashtex--session-input s))
  (dolist (proc (list (flashtex--session-viewer s) (flashtex--session-renderer s)))
    (when (process-live-p proc)
      (delete-process proc)))
  (delete-directory (flashtex--session-dir s) t))

(defun flashtex--stop-all ()
  "End every session."
  (mapc #'flashtex--stop (hash-table-values flashtex--sessions)))

;;;; Compiling

(defun flashtex--schedule (s)
  "Compile S `flashtex-delay' seconds after the last change.
A running compile is superseded once it has sent the page being edited:
the host then stops it, so a slow compile does not hold up the next
change.  Until then the change waits.  Superseding it earlier would leave
that page out after a change that makes the engine start over from the
first page (a new citation, the preamble): every keystroke's compile
would be stopped before reaching it."
  (setf (flashtex--session-pending s) t)
  (when-let* ((timer (flashtex--session-timer s))) (cancel-timer timer))
  (setf (flashtex--session-timer s) nil)
  (when (and (flashtex--session-ready s) (not (flashtex--held s)))
    (setf (flashtex--session-timer s)
          (run-with-timer flashtex-delay nil #'flashtex--compile s))))

(defun flashtex--held (s)
  "Whether a change of S waits for the running compile to reach its page."
  (when (flashtex--session-running s)
    (let ((page (or (flashtex--session-hold-page s)
                    (setf (flashtex--session-hold-page s)
                          (or (car (flashtex--edit-target s)) (flashtex--session-page s))))))
      (< (flashtex--session-reached s) page))))

(defun flashtex--release (s)
  "Compile the changes of S that waited, if any."
  (when (and (flashtex--session-pending s) (not (flashtex--session-timer s)))
    (flashtex--schedule s)))

(defconst flashtex--max-edit 65536
  "Changes replacing more characters than this send the whole buffer.")

(defun flashtex--byte-exact-p ()
  "Whether buffer positions map to the file's bytes as UTF-8 with LF."
  (let ((cs buffer-file-coding-system))
    (and (memq (coding-system-base cs) '(utf-8 utf-8-emacs prefer-utf-8 undecided us-ascii))
         (memq (coding-system-eol-type cs) '(0 nil))
         t)))

(defun flashtex--before-change (beg end)
  "Remember the text between BEG and END that a change will replace."
  (setq flashtex--before
        (and flashtex--tick (eql flashtex--tick (buffer-chars-modified-tick))
             (<= (- end beg) flashtex--max-edit)
             (cons beg (buffer-substring-no-properties beg end)))))

(defun flashtex--after-change (beg end old-len)
  "Queue the change of BEG..END (replacing OLD-LEN characters) for the host."
  (when-let* ((s flashtex--session)
              (rel (and buffer-file-name (flashtex--relative s buffer-file-name))))
    (setf (flashtex--session-last-buffer s) (current-buffer))
    (unless (flashtex--session-key-time s)
      (setf (flashtex--session-key-time s) (float-time)))
    (pcase-let ((`(,bbeg . ,old) flashtex--before))
      (setq flashtex--before nil)
      (if (not (and old (<= bbeg beg) (<= (+ (- beg bbeg) old-len) (length old))))
          (setq flashtex--tick nil)
        (push (list :path rel
                    :offset (+ (1- (position-bytes bbeg))
                               (string-bytes (substring old 0 (- beg bbeg))))
                    :delete (string-bytes (substring old (- beg bbeg) (+ (- beg bbeg) old-len)))
                    :insert (buffer-substring-no-properties beg end))
              (flashtex--session-edits s))
        (setq flashtex--tick (buffer-chars-modified-tick))))
    (flashtex--schedule s)))

(defun flashtex--changes (s)
  "The buffers and edits of S the host does not have yet, as a cons."
  (let (buffers full)
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when-let* (((eq flashtex--session s))
                    (file buffer-file-name)
                    (rel (flashtex--relative s file))
                    ((not (eql flashtex--tick (buffer-chars-modified-tick)))))
          (setq flashtex--tick (and (flashtex--byte-exact-p) (buffer-chars-modified-tick)))
          (push rel full)
          (push (list :path rel
                      :text (save-restriction
                              (widen)
                              (buffer-substring-no-properties (point-min) (point-max))))
                buffers))))
    (prog1 (cons (vconcat buffers)
                 (vconcat (cl-remove-if (lambda (e) (member (plist-get e :path) full))
                                        (reverse (flashtex--session-edits s)))))
      (setf (flashtex--session-edits s) nil))))

(defun flashtex--compile (s)
  "Send a COMPILE for the current state of S's buffers."
  (setf (flashtex--session-timer s) nil
        (flashtex--session-pending s) nil
        (flashtex--session-running s) nil
        (flashtex--session-hold-page s) nil
        (flashtex--session-compile-key-time s) (flashtex--session-key-time s)
        (flashtex--session-key-time s) nil)
  (let ((changes (flashtex--changes s)))
    (flashtex--send
     s 2 (list :id (cl-incf (flashtex--session-id s))
               :root (directory-file-name (flashtex--session-mirror s))
               :main (file-relative-name (flashtex--session-main s)
                                         (flashtex--session-project s))
               :format "pdflatex"
               :output_dir (directory-file-name (flashtex--session-output s))
               :shell_escape "off"
               :external_tools flashtex-external-tools
               :incremental t
               :viewport (flashtex--session-page s)
               :buffers (car changes)
               :edits (cdr changes)))))

;;;; Replies

(defun flashtex--receive (s output)
  "Handle OUTPUT from the host of S.
Writing to the viewer can run this filter again before it returns; such
nested calls only queue their output for the outer one."
  (with-current-buffer (flashtex--session-input s)
    (goto-char (point-max))
    (insert output))
  (unless (flashtex--session-receiving s)
    (setf (flashtex--session-receiving s) t)
    (unwind-protect
        (while-let ((frame (flashtex--next-frame s)))
          (flashtex--handle s (car frame) (cdr frame)))
      (setf (flashtex--session-receiving s) nil))))

(defun flashtex--handle (s kind body)
  "Handle the host frame of KIND with BODY for S."
  (pcase kind
    (#x41 (flashtex--hello s (flashtex--json body)))
    (#x42 (flashtex--started s (flashtex--json body)))
    (#x45 (flashtex--page s body))
    (#x47 (flashtex--sources s (flashtex--json body)))
    (#x48 (push (flashtex--json body) (flashtex--session-diagnostics s)))
    (#x4B (setf (flashtex--session-count s)
                (plist-get (flashtex--json body) :count)))
    (#x49 (flashtex--done s (flashtex--json body)))
    (#x4A (let ((err (flashtex--json body)))
            (message "FlashTeX: %s" (or (plist-get err :message) err))))))

(defun flashtex--hello (s hello)
  "Check the host's HELLO and start compiling S."
  (if (not (member "incremental" (append (plist-get hello :capabilities) nil)))
      (message "FlashTeX: the host does not compile incrementally")
    (setf (flashtex--session-ready s) t)
    (flashtex--schedule s)))

(defun flashtex--started (s started)
  "Reset the per-compile state of S for the compile STARTED.
Follow-up compiles after bibtex or makeindex start without a COMPILE."
  (setf (flashtex--session-diagnostics s) nil)
  (when (eql (plist-get started :id) (flashtex--session-id s))
    (setf (flashtex--session-running s) (plist-get started :id)
          (flashtex--session-reached s) -1
          (flashtex--session-hold-page s) nil))
  (unless (plist-get started :keep)
    (mapc #'clrhash (list (flashtex--session-resources s) (flashtex--session-pages s)
                          (flashtex--session-files s) (flashtex--session-spans s)))))

(defun flashtex--page (s body)
  "Keep the items of the PAGE BODY for source lookups in S."
  (let ((index (flashtex--u32-of body 0))
        (offset 124)
        items)
    (dotimes (_ (flashtex--u32-of body 120))
      (let ((len (flashtex--u32-of body (+ offset 4))))
        (when (= (flashtex--u32-of body offset) 3)
          (setq items (substring body (+ offset 8) (+ offset 8 len))))
        (setq offset (+ offset 8 len))))
    (puthash index (list items nil (substring body 88 120)) (flashtex--session-pages s))
    (when (flashtex--session-running s)
      (setf (flashtex--session-reached s) (max index (flashtex--session-reached s)))
      (let ((page (flashtex--session-hold-page s)))
        (when (and page (>= index page))
          (flashtex--release s))))))

(defun flashtex--sources (s sources)
  "Record the files and source spans of SOURCES for S."
  (seq-doseq (file (plist-get sources :files))
    (puthash (aref file 0) (file-truename (flashtex--original s (aref file 1)))
             (flashtex--session-files s)))
  (seq-doseq (span (plist-get sources :spans))
    (puthash (aref span 0) (cons (aref span 1) (aref span 2)) (flashtex--session-spans s))))

(defun flashtex--done (s done)
  "Publish the PDF of a finished compile DONE and refresh the preview of S.
Only the latest compile counts: the host's own follow-up compiles after
bibtex or makeindex carry their compile's id, and one that a newer compile
superseded ends as cancelled."
  (let* ((status (plist-get done :status))
         (pdf (plist-get done :pdf))
         (pages (or (plist-get done :pages) 0))
         (latest (eql (plist-get done :id) (flashtex--session-id s))))
    (when latest
      (setf (flashtex--session-running s) nil
            (flashtex--session-hold-page s) nil))
    (when (and latest (not (equal status "cancelled")))
      (when (and pdf (> pages 0))
        (let ((published (expand-file-name "preview.pdf" (flashtex--session-dir s)))
              (staged (expand-file-name "next.pdf" (flashtex--session-dir s))))
          (copy-file pdf staged t)
          (rename-file staged published t)
          (setf (flashtex--session-pdf s) published)))
      (setf (flashtex--session-count s) pages)
      (maphash (lambda (k _)
                 (when (>= k pages)
                   (remhash k (flashtex--session-pages s))
                   (remhash (cons #x45 k) (flashtex--session-resources s))))
               (flashtex--session-pages s))
      (flashtex--report s done)
      (let ((target (and flashtex-follow-edits (flashtex--edit-target s))))
        (setf (flashtex--session-page s)
              (max 0 (min (if target (car target) (flashtex--session-page s))
                          (1- (max pages 1)))))
        (flashtex--show s (cdr target)))
      (flashtex--preview-session s))
    (when latest
      (flashtex--release s))))

(defun flashtex--record-stats (s done)
  "Append a line about the compile DONE of S to the buffer `*flashtex-stats*'.
\"shown\" is the time from the change to its page on screen, when the
viewer showed it before the compile ended, and \"render\" what drawing
that page took in the viewer."
  (with-current-buffer (get-buffer-create "*flashtex-stats*")
    (goto-char (point-max))
    (when (= (point) 1)
      (insert "shown  render    ms  first  mode         restart  converged  typeset  passes  cause/reason\n"))
    (let ((num (lambda (k) (or (plist-get done k) "-")))
          (shown (flashtex--session-shown s)))
      (setf (flashtex--session-shown s) nil)
      (insert (format "%5s  %6s  %4.0f  %5s  %-11s  %7s  %9s  %7s  %6s  %s\n"
                      (if shown (format "%.0f" (car shown)) "-")
                      (if shown (format "%.0f" (cdr shown)) "-")
                      (or (plist-get done :elapsed_ms) 0)
                      (if-let* ((v (plist-get done :first_page_ms))) (format "%.0f" v) "-")
                      (or (plist-get done :mode) (plist-get done :status))
                      (funcall num :restart_page) (funcall num :converged_at)
                      (funcall num :typeset_pages) (funcall num :passes)
                      (string-join (delq nil (list (plist-get done :cause)
                                                   (plist-get done :cold_reason)))
                                   " "))))))

(defun flashtex--report (s done)
  "Write the diagnostics of S to its log and summarize DONE in the status."
  (let ((diags (reverse (flashtex--session-diagnostics s)))
        (errors 0))
    (with-current-buffer (get-buffer-create "*flashtex-log*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (d diags)
          (when (equal (plist-get d :severity) "error") (cl-incf errors))
          (insert (format "%s:%s: %s: %s\n"
                          (if-let* ((file (plist-get d :file)))
                              (flashtex--original s file)
                            (flashtex--session-main s))
                          (or (plist-get d :line) 1)
                          (plist-get d :severity)
                          (plist-get d :message))))
        (unless (derived-mode-p 'compilation-mode)
          (compilation-mode))))
    (setf (flashtex--session-errors s) errors)
    (force-mode-line-update t)
    (flashtex--record-stats s done)
    (flashtex--set-status
     s (format "%s %s, %.0f ms%s"
               (plist-get done :status) (or (plist-get done :mode) "")
               (or (plist-get done :elapsed_ms) 0)
               (if (> errors 0) (format ", %d error%s" errors (if (= errors 1) "" "s")) "")))))

;;;; Source mapping

(defconst flashtex--sp-per-bp 65781.76
  "Scaled points per PDF point.")

(defconst flashtex--item-sizes [nil 14 17 4 4 8 8 0 0 nil nil 4 4 1 4]
  "Operand bytes of each display-list item opcode; nil when variable.")

(defun flashtex--i32-of (string i)
  "The little-endian i32 at byte I of the unibyte STRING."
  (let ((n (flashtex--u32-of string i)))
    (if (>= n #x80000000) (- n #x100000000) n)))

(defun flashtex--decode (items)
  "The page ITEMS that have a source, as (GLYPHS DRAWINGS BY-SPAN).
GLYPHS is a vector of [X Y SPAN COLUMN PLACE]: the glyph origin in PDF
points from the top-left corner, and the item's place in ITEMS, counted
from 0.  DRAWINGS lists the rules, paths, images and forms as [PLACE
SPAN].  BY-SPAN maps each span to its glyphs."
  (let ((i 0) (n (length items)) (span 0) (place -1) points drawings
        (by-span (make-hash-table)))
    (while (< i n)
      (let* ((op (aref items i))
             (size (and (< op (length flashtex--item-sizes))
                        (aref flashtex--item-sizes op))))
        (setq i (1+ i) place (1+ place))
        (cond ((= op 1)
               (unless (= span 0)
                 (let ((glyph (vector (/ (flashtex--i32-of items (+ i 4)) flashtex--sp-per-bp)
                                      (/ (flashtex--i32-of items (+ i 8)) flashtex--sp-per-bp)
                                      span
                                      (logior (aref items (+ i 12)) (ash (aref items (+ i 13)) 8))
                                      place)))
                   (push glyph points)
                   (push glyph (gethash span by-span)))))
              ((memq op '(2 3 5 6))
               (unless (= span 0) (push (vector place span) drawings)))
              ((= op 12) (setq span (flashtex--u32-of items i)))
              ((memq op '(9 10)) (setq size (1+ (* 8 (aref items i)))))
              ((not size) (error "FlashTeX: unknown display-list item %d" op)))
        (setq i (+ i size))))
    (list (vconcat (nreverse points)) drawings by-span)))

(defun flashtex--decoded (s page)
  "`flashtex--decode' of PAGE of S, decoding it once."
  (when-let* ((entry (gethash page (flashtex--session-pages s))))
    (or (nth 1 entry)
        (setf (nth 1 entry) (if (car entry)
                                (flashtex--decode (car entry))
                              (list [] nil (make-hash-table)))))))

(defun flashtex--points (s page)
  "The glyphs of PAGE of S that have a source, as `flashtex--decode' gives them."
  (car (flashtex--decoded s page)))

(defun flashtex--source (s point)
  "The (FILE LINE BYTE-COLUMN) of the glyph POINT of S, or nil."
  (when-let* ((span (gethash (aref point 2) (flashtex--session-spans s)))
              (file (gethash (car span) (flashtex--session-files s))))
    (list file (cdr span) (aref point 3))))

(defun flashtex--forward (s file line column &optional exact)
  "Where S typeset LINE (and byte COLUMN) of FILE, as (PAGE X0 Y0 X1 Y1).
The rectangle covers the glyphs of the line on the page, in points.  Lines
that typeset nothing match a neighbour within two lines, unless EXACT.
Pages near the current one are searched first."
  (let ((wanted (make-hash-table)) (best-delta (if exact 1 3)))
    (maphash (lambda (id fid) (when (equal fid file) (puthash id t wanted)))
             (flashtex--session-files s))
    (let ((spans (make-hash-table)))
      (maphash (lambda (span src)
                 (when (gethash (car src) wanted)
                   (let ((delta (abs (- (cdr src) line))))
                     (when (< delta best-delta) (setq best-delta delta) (clrhash spans))
                     (when (= delta best-delta) (puthash span t spans)))))
               (flashtex--session-spans s))
      (when (> (hash-table-count spans) 0)
        (let* ((count (flashtex--session-count s))
               (current (flashtex--session-page s))
               (order (sort (number-sequence 0 (1- count))
                            :key (lambda (p) (abs (- p current))))))
          (cl-loop for page in order
                   for hits = (cl-remove-if-not (lambda (p) (gethash (aref p 2) spans))
                                                (flashtex--points s page))
                   when (> (length hits) 0)
                   return (flashtex--line-rect page hits column)))))))

(defun flashtex--line-rect (page hits column)
  "The rectangle on PAGE around the glyphs of HITS in the row nearest COLUMN."
  (let* ((anchor (car (sort (append hits nil)
                            :key (lambda (p) (abs (- (aref p 3) column))))))
         ;; Within half a line: sub- and superscripts share the row.
         (row (seq-filter (lambda (p) (< (abs (- (aref p 1) (aref anchor 1))) 6)) hits))
         (xs (mapcar (lambda (p) (aref p 0)) row))
         (ys (mapcar (lambda (p) (aref p 1)) row)))
    (list page (apply #'min xs) (- (apply #'min ys) 8)
          (+ (apply #'max xs) 5) (+ (apply #'max ys) 3))))

(defun flashtex--inverse (s page x y)
  "The (FILE LINE BYTE-COLUMN) of the glyph S typeset nearest X, Y on PAGE."
  (let ((best nil) (best-d (expt 32 2)))
    ;; Y is a click, usually above the glyph's baseline: weigh lines more
    ;; than columns.
    (seq-doseq (p (or (flashtex--points s page) []))
      (let ((d (+ (expt (- x (aref p 0)) 2) (* 4 (expt (+ (- y (aref p 1)) 3) 2)))))
        (when (and (< d best-d) (flashtex--source s p))
          (setq best p best-d d))))
    (and best (flashtex--source s best))))

(defun flashtex--position-source ()
  "The (FILE LINE BYTE-COLUMN) of point."
  (save-restriction
    (widen)
    (list (file-truename buffer-file-name) (line-number-at-pos nil t)
          (string-bytes (buffer-substring-no-properties (line-beginning-position) (point))))))

(defun flashtex--goto-source (file line column)
  "Visit FILE at LINE and byte COLUMN, in a window of this frame."
  (let ((buf (find-file-noselect file)))
    (pop-to-buffer buf '((display-buffer-reuse-window display-buffer-same-window)))
    (widen)
    (goto-char (point-min))
    (forward-line (1- line))
    (unless (= column #xFFFF)
      (goto-char (min (line-end-position)
                      (or (byte-to-position (+ (position-bytes (point)) column)) (point)))))
    (select-frame-set-input-focus (selected-frame))))

(defun flashtex--edit-target (s)
  "Where S typeset point of the buffer last edited, like `flashtex--forward'."
  (when-let* ((buf (flashtex--session-last-buffer s))
              ((buffer-live-p buf)))
    (with-current-buffer buf
      (apply #'flashtex--forward s (append (flashtex--position-source) '(t))))))

(defun flashtex-forward-search ()
  "Show the text at point in the viewer."
  (interactive)
  (let ((s (flashtex--current)))
    (flashtex--open-viewer s)
    (if-let* ((target (apply #'flashtex--forward s (flashtex--position-source))))
        (progn
          (setf (flashtex--session-page s) (car target))
          (flashtex--viewer-send s (list :page (car target) :mark (vconcat (cdr target)))))
      (message "FlashTeX: nothing typeset from this line"))))

;;;; Viewer

(defun flashtex--title (s)
  "The viewer's window title for S."
  (format "%s · %s" (file-name-nondirectory (flashtex--session-main s))
          (or (flashtex--session-status s) "starting")))

(defun flashtex--set-status (s status)
  "Set the STATUS of S, shown in the viewer's title."
  (setf (flashtex--session-status s) status))

(defun flashtex--write (proc frame)
  "Write the FRAME to PROC, the viewer or the renderer, when it runs."
  (when (process-live-p proc)
    (process-send-string proc frame)))

(defun flashtex--message (object)
  "The frame of the message OBJECT for the viewer or the renderer."
  (let ((body (json-serialize object)))
    (concat (flashtex--u32 (1+ (length body))) (unibyte-string 0) body)))

(defun flashtex--viewer-send (s object)
  "Send the message OBJECT to the viewer of S, when it runs."
  (flashtex--write (flashtex--session-viewer s) (flashtex--message object)))

(defun flashtex--forward-frame (s kind frame)
  "Pass the host FRAME of KIND on to the viewer and the renderer of S.
Fonts, images and forms are sent once per connection, so they are kept,
with the pages, for a viewer or renderer started later."
  (pcase kind
    ((or #x43 #x46) (puthash (cons kind (substring frame 5 9)) frame (flashtex--session-resources s)))
    (#x45 (puthash (cons kind (flashtex--u32-of frame 5)) frame (flashtex--session-resources s)))
    (#x44 (puthash (cons kind (plist-get (flashtex--json (substring frame 5)) :id))
                   frame (flashtex--session-resources s))))
  (flashtex--write (flashtex--session-viewer s) frame)
  (flashtex--write (flashtex--session-renderer s) frame))

(defun flashtex--show (s &optional focus)
  "Send the viewer of S the published PDF.
FOCUS is a rectangle of the current page to scroll into view."
  (when (flashtex--session-pdf s)
    (flashtex--viewer-send
     s (list :pdf (flashtex--session-pdf s)
             :pages (flashtex--session-count s)
             :page (flashtex--session-page s)
             :focus (if focus (vconcat focus) :null)
             :title (flashtex--title s)))))

(defun flashtex--viewer-receive (s output)
  "Handle the page turns and clicks the viewer of S reports in OUTPUT."
  (let ((lines (split-string (concat (flashtex--session-viewer-output s) output) "\n")))
    (setf (flashtex--session-viewer-output s) (car (last lines)))
    (dolist (line (butlast lines))
      (when-let* ((msg (ignore-error json-error (json-parse-string line :object-type 'plist))))
        (when-let* ((page (plist-get msg :page)))
          (setf (flashtex--session-page s) page))
        (when-let* ((page (plist-get msg :shown))
                    (since (flashtex--session-compile-key-time s)))
          (setf (flashtex--session-compile-key-time s) nil
                (flashtex--session-shown s)
                (cons (* 1000 (- (float-time) since)) (plist-get msg :ms))))
        (when-let* ((click (plist-get msg :click)))
          (if-let* ((source (flashtex--inverse s (aref click 0) (aref click 1) (aref click 2))))
              (apply #'flashtex--goto-source source)
            (message "FlashTeX: no source for this position")))))))

(defun flashtex--open-viewer (s)
  "Start the viewer of S unless it runs."
  (unless (process-live-p (flashtex--session-viewer s))
    (setf (flashtex--session-viewer-output s) "")
    (setf (flashtex--session-viewer s)
          (make-process
           :name "flashtex-viewer" :command (list (flashtex--program flashtex-viewer-program))
           :connection-type 'pipe :noquery t :coding '(utf-8-unix . binary)
           :stderr (get-buffer-create " *flashtex-viewer-errors*")
           :filter (lambda (_proc output) (flashtex--viewer-receive s output))
           :sentinel #'ignore))
    (flashtex--viewer-send s (list :crop (symbol-name flashtex-crop)))
    (maphash (lambda (_ frame) (flashtex--write (flashtex--session-viewer s) frame))
             (flashtex--session-resources s))
    (flashtex--show s)))

(defun flashtex--current ()
  "The session of the current buffer."
  (or flashtex--session (user-error "No FlashTeX preview here")))

(defun flashtex-viewer ()
  "Open the viewer of the current document again."
  (interactive)
  (flashtex--open-viewer (flashtex--current)))

(defun flashtex-output-directory ()
  "The directory the preview of the current document writes its .aux,
.bbl and .log files to.  They are those of the latest compile."
  (flashtex--session-output (flashtex--current)))

(defun flashtex-show-log ()
  "Show the diagnostics of the last compile."
  (interactive)
  (display-buffer "*flashtex-log*"))

(defun flashtex-resync ()
  "Copy the project files to the host again and recompile.
Changes on disk reach the preview by themselves where Emacs can watch
files; this is for the other cases."
  (interactive)
  (let ((s (flashtex--current)))
    (flashtex--copy-tree (flashtex--session-project s) (flashtex--session-mirror s)
                         (flashtex--session-output s))
    (flashtex--resend s)))

(defun flashtex--resend (s)
  "Send the whole of every buffer of S with the next compile."
  (dolist (buf (buffer-list))
    (when (eq (buffer-local-value 'flashtex--session buf) s)
      (with-current-buffer buf (setq flashtex--tick nil))))
  (flashtex--schedule s))

;;;; Previews in the buffer

(defcustom flashtex-preview-scale 1.0
  "The size of the previews in the buffer, relative to the default font.
At 1, 10pt text is as large as the default font."
  :type 'number)

(defcustom flashtex-preview-kinds '(formulas figures)
  "What `flashtex-preview-mode' shows typeset in the buffer.
`formulas' are the math, `figures' the environments of
`flashtex--figure-environments', `references' \\ref and its kin,
`citations' \\cite and its kin, and `text' the other paragraphs of the
document's body.  With `text', the whole document shows typeset but for
the paragraph point is in.  `flashtex-preview-toggle' changes this in a
buffer."
  :type '(set (const formulas) (const figures) (const references) (const citations)
              (const text)))

(defconst flashtex--figure-environments
  '("figure" "figure*" "table" "table*" "wrapfigure" "sidewaysfigure" "sidewaystable")
  "The environments previewed as figures.")

(defconst flashtex--display-environments
  '("equation" "equation*" "align" "align*" "gather" "gather*" "multline" "multline*"
    "flalign" "flalign*" "alignat" "alignat*" "eqnarray" "eqnarray*" "displaymath")
  "The environments previewed as displayed formulas.")

(defvar flashtex-mode)
(defvar flashtex-preview-mode)
(defvar text-scale-mode-step)
(defvar text-scale-mode-amount)

(defvar-local flashtex--preview-revealed nil
  "The preview overlays point is in, which show their source.")

(defvar-local flashtex--preview-timer nil
  "The timer of the next `flashtex--preview-refresh'.")

(defun flashtex--escaped-p (pos)
  "Whether an odd number of backslashes precedes POS."
  (save-excursion
    (goto-char pos)
    (cl-oddp (skip-chars-backward "\\\\"))))

(defun flashtex--comment-p (pos)
  "Whether POS follows an unescaped % on its line."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)) found)
      (while (and (not found) (search-backward "%" bol t))
        (setq found (not (flashtex--escaped-p (point)))))
      found)))

(defun flashtex--paragraph-bound (pos forward)
  "The blank line after POS, or before it unless FORWARD, or the buffer's end."
  (save-excursion
    (goto-char pos)
    (if (if forward
            (re-search-forward "\n[ \t]*\n" nil t)
          (re-search-backward "\n[ \t]*\n" nil t))
        (if forward (match-beginning 0) (match-end 0))
      (if forward (point-max) (point-min)))))

(defun flashtex--math-end (closer limit)
  "The end of the first match of CLOSER before LIMIT that is not escaped or
commented out, or nil."
  (let (found)
    (while (and (not found) (re-search-forward closer limit t))
      (unless (or (flashtex--escaped-p (match-beginning 0))
                  (flashtex--comment-p (match-beginning 0)))
        (setq found (point))))
    found))

(defun flashtex--math-regions (beg end)
  "The formulas that start between BEG and END, as (START END KIND),
KIND being `inline' or `display'.
A formula is opened by $, $$, \\(, \\[ or \\begin of one of
`flashtex--display-environments' that is not escaped or commented out,
and closed within its paragraph."
  (save-excursion
    (goto-char beg)
    (let ((opener (concat "\\$\\$?\\|\\\\[[(]\\|\\\\begin{\\("
                          (regexp-opt flashtex--display-environments) "\\)}"))
          regions)
      (while (re-search-forward opener end t)
        (let ((start (match-beginning 0))
              (open (match-string 0))
              (env (match-string 1)))
          (unless (or (flashtex--escaped-p start) (flashtex--comment-p start))
            (when-let* ((stop (flashtex--math-end
                               (cond (env (concat "\\\\end{" (regexp-quote env) "}"))
                                     ((equal open "\\[") "\\\\]")
                                     ((equal open "\\(") "\\\\)")
                                     (t (regexp-quote open)))
                               (flashtex--paragraph-bound (point) t))))
              (push (list start stop (if (member open '("$" "\\(")) 'inline 'display))
                    regions)))))
      (nreverse regions))))

(defun flashtex--figure-regions (beg end)
  "The figures that start between BEG and END, as (START END figure)."
  (save-excursion
    (goto-char beg)
    (let ((opener (concat "\\\\begin{\\(" (regexp-opt flashtex--figure-environments) "\\)}"))
          regions)
      (while (re-search-forward opener end t)
        (let ((start (match-beginning 0))
              (env (match-string 1)))
          (unless (or (flashtex--escaped-p start) (flashtex--comment-p start))
            (when-let* ((stop (flashtex--math-end
                               (concat "\\\\end{" (regexp-quote env) "}") nil)))
              (push (list start stop 'figure) regions)))))
      (nreverse regions))))

(defconst flashtex--command-regexps
  '((references . "\\\\\\(?:eq\\|page\\|auto\\|name\\|[cC]\\|v\\|V\\)?ref\\*?{[^{}]*}")
    (citations . "\\\\[a-zA-Z]*cite[a-zA-Z]*\\*?\\(?:\\[[^]]*\\]\\)\\{0,2\\}{[^{}]*}"))
  "The commands previewed as each kind of `flashtex-preview-kinds'.")

(defun flashtex--command-regions (kind beg end)
  "The commands of KIND that start between BEG and END, as (START END
inline)."
  (save-excursion
    (goto-char beg)
    (let (regions)
      (while (re-search-forward (alist-get kind flashtex--command-regexps) end t)
        (unless (or (flashtex--escaped-p (match-beginning 0))
                    (flashtex--comment-p (match-beginning 0)))
          (push (list (match-beginning 0) (match-end 0) 'inline) regions)))
      (nreverse regions))))

(defun flashtex--body ()
  "The start and end of the document's body, or of the buffer if it has
no \\begin{document}."
  (save-excursion
    (goto-char (point-min))
    (if (re-search-forward "^[ \t]*\\\\begin{document}.*\n?" nil t)
        (cons (point) (if (re-search-forward "^[ \t]*\\\\end{document}" nil t)
                          (match-beginning 0)
                        (point-max)))
      (cons (point-min) (point-max)))))

(defun flashtex--text-regions (beg end skip)
  "The paragraphs of the body that start between BEG and END, as (START
END text), split around the regions SKIP, which come in order."
  (pcase-let ((`(,body-beg . ,body-end) (flashtex--body))
              (regions nil))
    (save-excursion
      (goto-char (max beg body-beg))
      (while (progn (skip-chars-forward " \t\n") (< (point) (min end body-end)))
        (let ((from (point))
              (stop (min body-end (flashtex--paragraph-bound (point) t))))
          (dolist (r skip)
            (when (and (< (car r) stop) (> (nth 1 r) from))
              (push (list from (car r)) regions)
              (setq from (nth 1 r))))
          (push (list from stop) regions)
          (goto-char (max stop (1+ (point)))))))
    (cl-loop for (from stop) in (nreverse regions)
             for start = (save-excursion (goto-char from) (skip-chars-forward " \t\n" stop) (point))
             ;; The spaces after the last word stay, as typing goes on there.
             for end = (save-excursion (goto-char stop) (skip-chars-backward " \t\n" start)
                                       (skip-chars-forward " \t" (line-end-position)) (point))
             when (< start end) collect (list start end 'text))))

(defun flashtex--line-col (pos)
  "The line and byte column of POS, as (LINE . COLUMN)."
  (save-excursion
    (goto-char pos)
    (cons (line-number-at-pos nil t)
          (string-bytes (buffer-substring-no-properties (line-beginning-position) pos)))))

(defun flashtex--line-spans (s file)
  "The spans of S in FILE, in a table by line."
  (let (ids (table (make-hash-table)))
    (maphash (lambda (id name) (when (equal name file) (push id ids)))
             (flashtex--session-files s))
    (maphash (lambda (span src)
               (when (memq (car src) ids) (push span (gethash (cdr src) table))))
             (flashtex--session-spans s))
    table))

(defun flashtex--page-order (s guess)
  "The pages of S, from GUESS on first."
  (let ((count (flashtex--session-count s)))
    (append (number-sequence (min guess (max 0 (1- count))) (1- count))
            (number-sequence (1- (min guess count)) 0 -1))))

(defun flashtex--excerpt (s lines from to guess display)
  "Where S typeset the text from FROM to TO, as a list of (PAGE PLACES
BASELINE).  FROM and TO are (LINE . COLUMN), both included, of a file
whose spans LINES has (`flashtex--line-spans').  PLACES are the places in
the page's items of the glyphs typeset from the text, with the rules,
paths, images and forms of its lines among them, and BASELINE that of the
line of text they are set in, in points from the top of the page.  A
formula that is not DISPLAY and that TeX broke across lines has a part
for each line; a DISPLAY formula has one part, without a baseline.  The
pages from GUESS on are tried first."
  (let ((spans (cl-loop for line from (car from) to (car to) append (gethash line lines))))
    (cl-loop
     for page in (flashtex--page-order s guess)
     for decoded = (flashtex--decoded s page)
     for glyphs = (and decoded
                       (cl-loop for span in spans
                                for line = (cdr (gethash span (flashtex--session-spans s)))
                                append (cl-remove-if-not
                                        (lambda (g)
                                          (let ((col (aref g 3)))
                                            (if (= col #xFFFF)
                                                (< (car from) line (car to))
                                              (and (or (> line (car from)) (>= col (cdr from)))
                                                   (or (< line (car to)) (<= col (cdr to)))))))
                                        (gethash span (nth 2 decoded)))))
     when glyphs
     return
     (let ((glyphs (sort glyphs :key (lambda (g) (aref g 4)))))
       (mapcar (lambda (row)
                 (cons page (flashtex--row (car decoded) (nth 1 decoded) spans row display)))
               (if display (list glyphs) (flashtex--lines glyphs)))))))

(defun flashtex--block-excerpt (s lines first last guess)
  "Where S typeset the lines FIRST to LAST of a file whose spans LINES
has, as a list of (PAGE PLACES): the places of their glyphs, rules,
paths, images and forms on the first page that has any, from GUESS on,
and on the pages next to it that have any."
  (let* ((spans (cl-loop for line from first to last append (gethash line lines)))
         (places (lambda (page)
                   (when-let* ((decoded (flashtex--decoded s page)))
                     (let (places)
                       (dolist (span spans)
                         (dolist (g (gethash span (nth 2 decoded)))
                           (push (aref g 4) places)))
                       (dolist (d (nth 1 decoded))
                         (when (memq (aref d 1) spans)
                           (push (aref d 0) places)))
                       (and places (list page (sort places #'<)))))))
         (hit (and spans (cl-loop for page in (flashtex--page-order s guess)
                                  thereis (funcall places page)))))
    (when hit
      (let ((parts (list hit)))
        (cl-loop for page downfrom (1- (car hit)) to 0
                 while (when-let* ((part (funcall places page))) (push part parts)))
        (setq parts (nreverse parts))
        (cl-loop for page from (1+ (car hit)) below (flashtex--session-count s)
                 while (when-let* ((part (funcall places page))) (push part parts)))
        (nreverse parts)))))

(defun flashtex--lines (glyphs)
  "GLYPHS, in the order TeX set them, split where TeX broke the line.
A glyph well below and left of the one before starts a new line, and one
well above and right of it a new column."
  (let (lines line prev)
    (dolist (g glyphs)
      (when (and prev
                 (let ((dx (- (aref g 0) (aref prev 0)))
                       (dy (- (aref g 1) (aref prev 1))))
                   (or (and (> dy 8) (< dx -30))
                       (and (< dy -8) (> dx 30)))))
        (push (nreverse line) lines)
        (setq line nil))
      (push g line)
      (setq prev g))
    (nreverse (cons (nreverse line) lines))))

(defun flashtex--row (all drawings spans glyphs display)
  "The row of GLYPHS for `flashtex--excerpt', as (PLACES BASELINE).
ALL and DRAWINGS are the page's glyphs and drawings, SPANS those of the
text; the baseline is left out for a DISPLAY formula."
  (let* ((places (mapcar (lambda (g) (aref g 4)) glyphs))
         (lo (car places))
         (hi (car (last places))))
    (dolist (d drawings)
      (when (and (< lo (aref d 0) hi) (memq (aref d 1) spans))
        (push (aref d 0) places)))
    (list (sort places #'<) (and (not display) (flashtex--baseline all glyphs lo hi)))))

(defun flashtex--baseline (all glyphs lo hi)
  "The baseline of the line GLYPHS are set in, from ALL the page's glyphs.
LO and HI are the first and last place of GLYPHS.  It is that of the glyph
before them or after them, if that is beside them, else that of their
first glyph."
  (let* ((ys (mapcar (lambda (g) (aref g 1)) glyphs))
         (top (- (apply #'min ys) 3))
         (bottom (+ (apply #'max ys) 3))
         (i (or (cl-position-if (lambda (g) (>= (aref g 4) lo)) all) 0))
         (j (or (cl-position-if (lambda (g) (> (aref g 4) hi)) all) (length all)))
         (beside (lambda (k) (and (< -1 k (length all))
                                  (<= top (aref (aref all k) 1) bottom)
                                  (aref (aref all k) 1)))))
    (or (funcall beside (1- i)) (funcall beside j) (aref (car glyphs) 1))))

(defun flashtex--hex (color fallback)
  "COLOR as #rrggbb, or FALLBACK when it is not a known colour."
  (if-let* ((rgb (and color (color-name-to-rgb color))))
      (apply #'color-rgb-to-hex (append rgb '(2)))
    fallback))

(defun flashtex--preview-style ()
  "The scale, in pixels per point, and the colours of the previews.
The scale follows the size of the buffer's text, `text-scale-mode' too."
  (list (* flashtex-preview-scale
           (if (bound-and-true-p text-scale-mode)
               (expt text-scale-mode-step text-scale-mode-amount)
             1)
           (/ (or (ignore-errors (aref (font-info (face-font 'default)) 2))
                  (default-font-height))
              10.0))
        (flashtex--hex (face-foreground 'default nil t) "#000000")
        (flashtex--hex (face-background 'default nil t) "#ffffff")))

(defun flashtex--preview-request (s ov parts style)
  "Have the renderer of S draw PARTS for the overlay OV.
PARTS come from `flashtex--excerpt', set side by side, or from
`flashtex--block-excerpt', stacked, as the kind of OV wants.  STYLE is
from `flashtex--preview-style'.  Nothing is drawn again that is shown
already."
  (pcase-let* ((`(,scale ,fg ,bg) style)
               (key (list (mapcar (lambda (part)
                                    (nth 2 (gethash (car part) (flashtex--session-pages s))))
                                  parts)
                          parts style)))
    (unless (equal key (overlay-get ov 'flashtex-key))
      (let ((id (cl-incf (flashtex--session-render-id s))))
        (overlay-put ov 'flashtex-key key)
        (overlay-put ov 'flashtex-render id)
        (puthash id ov (flashtex--session-renders s))
        (flashtex--write
         (flashtex--session-renderer s)
         (flashtex--message
          (list :render id :scale scale :fg fg :bg bg
                :layout (if (memq (overlay-get ov 'flashtex-kind) '(inline display)) "row" "column")
                :parts (vconcat
                        (mapcar (pcase-lambda (`(,page ,places ,baseline))
                                  (list :page page :items (vconcat places)
                                        :baseline (or baseline :null)))
                                parts)))))))))

(defun flashtex--inside-p (ov pos)
  "Whether POS is in the preview overlay OV.  The end of a paragraph or
figure counts, so that point there shows its source."
  (and (<= (overlay-start ov) pos)
       (if (memq (overlay-get ov 'flashtex-kind) '(inline display))
           (< pos (overlay-end ov))
         (<= pos (overlay-end ov)))))

(defun flashtex--preview-show (ov)
  "Show the image of OV in place of its source, or while point is in it,
the source, followed by the image.  The image of a displayed formula, a
figure or a paragraph then goes on a line of its own."
  (with-current-buffer (overlay-buffer ov)
    (let ((image (overlay-get ov 'flashtex-image))
          (kind (overlay-get ov 'flashtex-kind))
          (inside (flashtex--inside-p ov (point))))
      (when inside
        (cl-pushnew ov flashtex--preview-revealed))
      (overlay-put ov 'display (unless inside image))
      (overlay-put ov 'after-string
                   (and inside image
                        (concat (propertize " " 'cursor t)
                                (unless (eq kind 'inline) "\n")
                                (propertize " " 'display image)))))))

(defun flashtex--renderer-receive (s output)
  "Put the images the renderer of S sends in OUTPUT on their overlays."
  (let ((lines (split-string (concat (flashtex--session-renderer-output s) output) "\n")))
    (setf (flashtex--session-renderer-output s) (car (last lines)))
    (dolist (line (butlast lines))
      (when-let* ((msg (ignore-error json-error (json-parse-string line :object-type 'plist)))
                  (id (plist-get msg :rendered))
                  (ov (gethash id (flashtex--session-renders s))))
        (remhash id (flashtex--session-renders s))
        (when-let* (((overlay-buffer ov))
                    ((eql (overlay-get ov 'flashtex-render) id))
                    (png (plist-get msg :png)))
          (overlay-put ov 'flashtex-image
                       (create-image (base64-decode-string png) 'png t
                                     :ascent (or (plist-get msg :ascent) 'center)
                                     :scale 1.0))
          (flashtex--preview-show ov))))))

(defun flashtex--open-renderer (s)
  "Start the renderer of S unless it runs."
  (unless (process-live-p (flashtex--session-renderer s))
    (setf (flashtex--session-renderer-output s) "")
    (let ((proc (make-process
                 :name "flashtex-renderer"
                 :command (list (flashtex--program flashtex-viewer-program) "--render")
                 :connection-type 'pipe :noquery t :coding '(utf-8-unix . binary)
                 :stderr (get-buffer-create " *flashtex-renderer-errors*")
                 :filter (lambda (_proc output) (flashtex--renderer-receive s output))
                 :sentinel #'ignore)))
      (setf (flashtex--session-renderer s) proc)
      (maphash (lambda (_ frame) (flashtex--write proc frame))
               (flashtex--session-resources s)))))

(defun flashtex--preview-regions (beg end)
  "The regions to preview of `flashtex-preview-kinds' that start between
BEG and END, as (START END KIND)."
  (let ((figures (and (or (memq 'figures flashtex-preview-kinds)
                          (memq 'text flashtex-preview-kinds))
                      (flashtex--figure-regions beg end))))
    (let ((math (and (memq 'formulas flashtex-preview-kinds) (flashtex--math-regions beg end))))
      (append math
              (cl-loop for kind in '(references citations)
                       when (memq kind flashtex-preview-kinds)
                       append (cl-remove-if (lambda (r)
                                              (cl-some (lambda (m) (and (<= (car m) (car r))
                                                                        (<= (nth 1 r) (nth 1 m))))
                                                       math))
                                            (flashtex--command-regions kind beg end)))
              (and (memq 'figures flashtex-preview-kinds) figures)
              (and (memq 'text flashtex-preview-kinds) (flashtex--text-regions beg end figures))))))

(defun flashtex--preview-excerpt (s lines start stop kind guess)
  "Where S typeset the region from START to STOP of KIND, as the parts
`flashtex--preview-request' takes.  A paragraph takes in the blank lines
after it, which TeX reads as it breaks the paragraph into lines."
  (if (memq kind '(inline display))
      (flashtex--excerpt s lines (flashtex--line-col start) (flashtex--line-col (1- stop))
                         guess (eq kind 'display))
    (flashtex--block-excerpt s lines (line-number-at-pos start t)
                             (save-excursion
                               (goto-char stop)
                               (if (eq kind 'text)
                                   (progn (skip-chars-forward " \t\n")
                                          (max (line-number-at-pos stop t)
                                               (1- (line-number-at-pos nil t))))
                                 (line-number-at-pos nil t)))
                             guess)))

(defun flashtex--preview-overlay (start stop kind old)
  "The preview overlay of KIND from START to STOP: the one of OLD that
covers just that, or a new one.  A new one shows the image of an overlay
of OLD of its kind that it overlaps until its own arrives, so the
preview does not blink while its text changes."
  (or (cl-find-if (lambda (ov) (and (= (overlay-start ov) start)
                                    (= (overlay-end ov) stop)
                                    (eq (overlay-get ov 'flashtex-kind) kind)))
                  old)
      (let* ((block (not (memq kind '(inline display))))
             ;; Text typed at the end of a paragraph or figure joins it.
             (ov (make-overlay start stop nil t block))
             (prev (cl-find-if (lambda (o) (and (eq (overlay-get o 'flashtex-kind) kind)
                                                (< (overlay-start o) stop)
                                                (< start (overlay-end o))))
                               old)))
        (overlay-put ov 'flashtex-preview t)
        (overlay-put ov 'flashtex-kind kind)
        ;; Paragraphs and figures cover the formulas in them.
        (overlay-put ov 'priority (if block 1 0))
        (overlay-put ov 'evaporate t)
        (when-let* ((image (and prev (overlay-get prev 'flashtex-image))))
          (overlay-put ov 'flashtex-image image)
          (flashtex--preview-show ov))
        ov)))

(defun flashtex--preview-refresh (buffer)
  "Bring the previews BUFFER shows in its windows up to date."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq flashtex--preview-timer nil)
      (when-let* ((s flashtex--session)
                  (file buffer-file-name)
                  (lines (flashtex--line-spans s (file-truename file)))
                  (style (flashtex--preview-style))
                  (guess (flashtex--session-page s)))
        (save-restriction
          (widen)
          (dolist (w (get-buffer-window-list buffer nil t))
            (let* ((beg (flashtex--paragraph-bound (window-start w) nil))
                   (end (flashtex--paragraph-bound (window-end w t) t))
                   (old (cl-remove-if-not (lambda (ov) (overlay-get ov 'flashtex-preview))
                                          (overlays-in beg end))))
              (pcase-dolist (`(,start ,stop ,kind) (flashtex--preview-regions beg end))
                (let ((ov (flashtex--preview-overlay start stop kind old)))
                  (setq old (delq ov old))
                  (when-let* ((parts (flashtex--preview-excerpt s lines start stop kind guess)))
                    (setq guess (caar parts))
                    (flashtex--preview-request s ov parts style))))
              (mapc #'delete-overlay old))))))))

(defun flashtex--preview-schedule (&rest _)
  "Refresh the previews of the current buffer shortly."
  (when (and flashtex-preview-mode (not flashtex--preview-timer))
    (setq flashtex--preview-timer
          (run-with-timer 0.05 nil #'flashtex--preview-refresh (current-buffer)))))

(defun flashtex--preview-session (s)
  "Refresh the previews of the buffers of S shortly."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (eq flashtex--session s)
        (flashtex--preview-schedule)))))

(defun flashtex--preview-all (&rest _)
  "Refresh the previews of every buffer shortly, as after a new font or theme."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (flashtex--preview-schedule))))

(defun flashtex--preview-reveal ()
  "Show the source of the previews point is in, and the images of those it left."
  (let* ((pos (point))
         (now (cl-remove-if-not (lambda (ov) (and (overlay-get ov 'flashtex-preview)
                                                  (flashtex--inside-p ov pos)))
                                (overlays-in (max (point-min) (1- pos)) (min (point-max) (1+ pos)))))
         (old flashtex--preview-revealed))
    (unless (and (cl-subsetp now old) (cl-subsetp old now))
      (setq flashtex--preview-revealed now)
      (dolist (ov (cl-union old now))
        (when (overlay-buffer ov)
          (flashtex--preview-show ov))))))

(defun flashtex-preview-toggle (kind)
  "Show KIND of `flashtex-preview-kinds' typeset in this buffer, or not.
`text' shows the whole document.  This turns on `flashtex-preview-mode'
if needed."
  (interactive (list (intern (completing-read
                              "Toggle preview of: "
                              '("formulas" "figures" "references" "citations" "text")
                              nil t))))
  (setq-local flashtex-preview-kinds
              (if (memq kind flashtex-preview-kinds)
                  (remq kind flashtex-preview-kinds)
                (cons kind flashtex-preview-kinds)))
  (flashtex-preview-mode 1)
  (message "FlashTeX: previewing %s"
           (if flashtex-preview-kinds
               (mapconcat #'symbol-name flashtex-preview-kinds ", ")
             "nothing")))

(dolist (kind '(formulas figures references citations text))
  (defalias (intern (format "flashtex-preview-toggle-%s" kind))
    (lambda () (interactive) (flashtex-preview-toggle kind))
    (format "Toggle the preview of %s in this buffer." kind)))

(defun flashtex--menu-label (label on)
  "LABEL, followed by whether it is ON, for `flashtex-menu'."
  (concat label " "
          (if on
              (propertize "(on)" 'face 'transient-value)
            (propertize "(off)" 'face 'transient-inactive-value))))

(defun flashtex--menu-value (label value)
  "LABEL, followed by VALUE, for `flashtex-menu'."
  (concat label " " (propertize (format "(%s)" value) 'face 'transient-value)))

(defun flashtex--kind-label (kind)
  "The description of KIND in `flashtex-menu', with whether it is on."
  (flashtex--menu-label (if (eq kind 'text) "Whole document" (capitalize (symbol-name kind)))
                        (and flashtex-preview-mode (memq kind flashtex-preview-kinds))))

(defun flashtex-set-preview-scale (scale)
  "Set `flashtex-preview-scale' to SCALE and redraw the previews."
  (interactive (list (read-number "Preview scale: " flashtex-preview-scale)))
  (setq flashtex-preview-scale scale)
  (flashtex--preview-all))

(defun flashtex-cycle-crop ()
  "Set `flashtex-crop' to the next crop, and the viewer's with it."
  (interactive)
  (setq flashtex-crop (pcase flashtex-crop ('off 'margins) ('margins 'body) (_ 'off)))
  (when flashtex--session
    (flashtex--viewer-send flashtex--session (list :crop (symbol-name flashtex-crop)))))

(defun flashtex-set-delay (seconds)
  "Set `flashtex-delay' to SECONDS."
  (interactive (list (read-number "Seconds to wait before compiling: " flashtex-delay)))
  (setq flashtex-delay seconds))

(defun flashtex-toggle-external-tools ()
  "Switch `flashtex-external-tools' between \"auto\" and \"off\"."
  (interactive)
  (setq flashtex-external-tools (if (equal flashtex-external-tools "auto") "off" "auto")))

(defun flashtex-toggle-follow-edits ()
  "Toggle `flashtex-follow-edits'."
  (interactive)
  (setq flashtex-follow-edits (not flashtex-follow-edits)))

(defun flashtex-toggle-tikz-externalize ()
  "Toggle `flashtex-tikz-externalize', for the sessions started after."
  (interactive)
  (setq flashtex-tikz-externalize (not flashtex-tikz-externalize)))

;;;###autoload (autoload 'flashtex-menu "flashtex" nil t)
(transient-define-prefix flashtex-menu ()
  "The preview of the current document, what it shows and its options."
  [["Preview"
    ("m" flashtex-mode
     :description (lambda () (flashtex--menu-label "Live preview" flashtex-mode))
     :transient t)
    ("v" "Show point in the viewer" flashtex-forward-search)
    ("o" "Open the viewer again" flashtex-viewer)
    ("k" flashtex-cycle-crop
     :description (lambda () (flashtex--menu-value "Crop" flashtex-crop))
     :transient t)
    ("l" "Show the log" flashtex-show-log)
    ("R" "Copy the project again" flashtex-resync)]
   ["In the buffer"
    ("p" flashtex-preview-mode
     :description (lambda () (flashtex--menu-label "Typeset" flashtex-preview-mode))
     :transient t)
    ("f" flashtex-preview-toggle-formulas
     :description (lambda () (flashtex--kind-label 'formulas)) :transient t)
    ("g" flashtex-preview-toggle-figures
     :description (lambda () (flashtex--kind-label 'figures)) :transient t)
    ("r" flashtex-preview-toggle-references
     :description (lambda () (flashtex--kind-label 'references)) :transient t)
    ("c" flashtex-preview-toggle-citations
     :description (lambda () (flashtex--kind-label 'citations)) :transient t)
    ("t" flashtex-preview-toggle-text
     :description (lambda () (flashtex--kind-label 'text)) :transient t)
    ("s" flashtex-set-preview-scale
     :description (lambda () (flashtex--menu-value "Scale" flashtex-preview-scale))
     :transient t)]
   ["Compiling"
    ("d" flashtex-set-delay
     :description (lambda () (flashtex--menu-value "Delay" flashtex-delay))
     :transient t)
    ("e" flashtex-toggle-external-tools
     :description (lambda () (flashtex--menu-label "External tools"
                                                   (equal flashtex-external-tools "auto")))
     :transient t)
    ("F" flashtex-toggle-follow-edits
     :description (lambda () (flashtex--menu-label "Follow edits" flashtex-follow-edits))
     :transient t)
    ("x" flashtex-toggle-tikz-externalize
     :description (lambda () (flashtex--menu-label "TikZ externalize"
                                                   flashtex-tikz-externalize))
     :transient t)]])

;;;###autoload
(define-minor-mode flashtex-preview-mode
  "Show the formulas of the buffer as FlashTeX typesets them, or what
else `flashtex-preview-kinds' says.  While point is in a formula, its
source shows, followed by its image; in a paragraph, its source.  The
images follow the edits as the viewer does, and the size of the buffer's
text.  This turns on `flashtex-mode' if needed."
  :lighter nil
  (save-restriction
    (widen)
    (remove-overlays (point-min) (point-max) 'flashtex-preview t))
  (setq flashtex--preview-revealed nil)
  (remove-hook 'post-command-hook #'flashtex--preview-reveal t)
  (remove-hook 'window-scroll-functions #'flashtex--preview-schedule t)
  (remove-hook 'text-scale-mode-hook #'flashtex--preview-schedule t)
  (when flashtex-preview-mode
    (unless flashtex-mode
      (flashtex-mode 1))
    (if (not flashtex-mode)
        (setq flashtex-preview-mode nil)
      (flashtex--open-renderer flashtex--session)
      (add-hook 'post-command-hook #'flashtex--preview-reveal nil t)
      (add-hook 'window-scroll-functions #'flashtex--preview-schedule nil t)
      (add-hook 'text-scale-mode-hook #'flashtex--preview-schedule nil t)
      (add-hook 'after-setting-font-hook #'flashtex--preview-all)
      (add-hook 'enable-theme-functions #'flashtex--preview-all)
      (flashtex--preview-schedule))))

;;;; Installation

(defcustom flashtex-install-directory (locate-user-emacs-file "flashtex/")
  "Where `flashtex-install' puts the engine host and the viewer.
The programs are looked for there when they are not on the variable
`exec-path'."
  :type 'directory)

(defconst flashtex--source-directory
  (file-name-directory (file-truename (or load-file-name buffer-file-name default-directory)))
  "The directory flashtex.el comes from.
In a source checkout, the build files are next to it.")

(defconst flashtex--viewer-check
  "import gi; gi.require_version('Gtk', '4.0'); from gi.repository import Gtk; import pymupdf"
  "Python code that fails when the viewer's modules are missing.")

(defun flashtex--program (program)
  "The executable of PROGRAM.
On the variable `exec-path', else the one `flashtex-install' installed."
  (or (executable-find program)
      (let ((file (expand-file-name program (expand-file-name "bin" flashtex-install-directory))))
        (and (file-executable-p file) file))))

(defun flashtex--missing ()
  "The programs the preview needs that are not installed."
  (seq-remove #'flashtex--program (list flashtex-host-program flashtex-viewer-program)))

(defconst flashtex-version "0.2.0"
  "The version of flashtex.el, which picks the release to download.")

(defcustom flashtex-release-url
  "https://github.com/vale981/flashtex.el/releases/download/v%s/"
  "Where `flashtex-install' downloads the prebuilt programs from.
A format string giving the release's URL for `flashtex-version'.  The
release holds flashtex-ARCH-linux.tar.gz per architecture and their
SHA256SUMS."
  :type 'string)

(defun flashtex--install-problems (build)
  "What installing and running the programs needs and is missing, as strings.
With BUILD, what building them from source needs too."
  (let (problems)
    (when build
      (unless (file-exists-p (expand-file-name "Makefile" flashtex--source-directory))
        (push (format "%s has no build files; install the programs as flashtex.el's \
README describes" flashtex--source-directory)
              problems))
      (dolist (tool '("git" "make" "cargo" "cc"))
        (unless (executable-find tool)
          (push (format "`%s' is not on `exec-path'" tool) problems))))
    (dolist (tool '("python3" "tar"))
      (unless (executable-find tool)
        (push (format "`%s' is not on `exec-path'" tool) problems)))
    (unless (executable-find "kpsewhich")
      (push "TeX Live is not on `exec-path' (no `kpsewhich')" problems))
    (when (and (executable-find "python3")
               (/= 0 (call-process "python3" nil nil nil "-c" flashtex--viewer-check)))
      (push "Python cannot load GTK 4 (PyGObject) or PyMuPDF" problems))
    (nreverse problems)))

(defun flashtex--fetch (url)
  "The body of URL as a unibyte string, or nil if it cannot be fetched."
  (when-let* ((buffer (condition-case nil
                          (url-retrieve-synchronously url t t 300)
                        (file-error nil))))
    (with-current-buffer buffer
      (unwind-protect
          (when (and (boundp 'url-http-response-status)
                     (eql url-http-response-status 200))
            (goto-char (point-min))
            (when (re-search-forward "\r?\n\r?\n" nil t)
              (string-to-unibyte (buffer-substring-no-properties (point) (point-max)))))
        (kill-buffer)))))

(defun flashtex--install-release ()
  "Install the programs of the release for `flashtex-version'.
Return nil when there is none for this version and architecture."
  (let* ((base (format flashtex-release-url flashtex-version))
         (asset (format "flashtex-%s-linux.tar.gz"
                        (car (split-string system-configuration "-"))))
         (sums (flashtex--fetch (concat base "SHA256SUMS")))
         (sum (and sums (string-match (concat "^\\([0-9a-f]\\{64\\}\\)  "
                                              (regexp-quote asset) "$")
                                      sums)
                   (match-string 1 sums))))
    (when sum
      (message "FlashTeX: downloading %s..." asset)
      (let ((tarball (flashtex--fetch (concat base asset)))
            (file (make-temp-file "flashtex-" nil ".tar.gz"))
            (dir (expand-file-name flashtex-install-directory)))
        (unless tarball
          (user-error "FlashTeX: downloading %s%s failed" base asset))
        (unless (equal (secure-hash 'sha256 tarball) sum)
          (user-error "FlashTeX: %s does not match its SHA-256 in the release" asset))
        (unwind-protect
            (let ((coding-system-for-write 'binary))
              (write-region tarball nil file nil 'silent)
              (make-directory dir t)
              (unless (eql 0 (call-process "tar" nil nil nil "-xzf" file "-C" dir))
                (user-error "FlashTeX: unpacking %s into %s failed" asset dir)))
          (delete-file file))
        t))))

;;;###autoload
(defun flashtex-install (&optional build then)
  "Install the engine host and the viewer into `flashtex-install-directory'.
Download them from flashtex.el's release for `flashtex-version' (see
`flashtex-release-url'), checking their SHA-256.  Without a release for
this version and architecture, or with a prefix argument BUILD, build
them from source instead: fetch FlashTeX's sources, apply flashtex.el's
patches and build them with the Makefile next to flashtex.el, in a
compilation buffer.  Building takes a few minutes and needs git, make,
cargo (a recent stable Rust) and a C compiler.  Either way the viewer
needs Python with PyGObject (GTK 4) and PyMuPDF.  Call THEN, if non-nil,
once the installation succeeded."
  (interactive "P")
  (when-let* ((problems (flashtex--install-problems nil)))
    (user-error "FlashTeX cannot be installed: %s" (string-join problems "; ")))
  (if (and (not build) (flashtex--install-release))
      (progn
        (message "FlashTeX: installed version %s in %s" flashtex-version
                 flashtex-install-directory)
        (when then (funcall then)))
    (unless build
      (message "FlashTeX: no prebuilt programs for version %s on this system; building them"
               flashtex-version))
    (flashtex--install-from-source then)))

(defun flashtex--install-from-source (then)
  "Build and install the programs with the Makefile, then call THEN."
  (when-let* ((problems (flashtex--install-problems t)))
    (user-error "FlashTeX cannot be built: %s" (string-join problems "; ")))
  (let* ((dir (directory-file-name (expand-file-name flashtex-install-directory)))
         (default-directory flashtex--source-directory)
         (buffer (compilation-start
                  (mapconcat #'shell-quote-argument
                             (list "make" (concat "BUILD=" dir "/build") (concat "PREFIX=" dir)
                                   "install")
                             " ")
                  nil (lambda (_) "*flashtex-install*"))))
    (with-current-buffer buffer
      (add-hook 'compilation-finish-functions
                (lambda (_buffer status)
                  (if (not (string-prefix-p "finished" status))
                      (message "FlashTeX: the installation failed; see %s" (buffer-name buffer))
                    (message "FlashTeX: installed in %s" dir)
                    (when then (funcall then))))
                nil t))))

(defun flashtex--offer-install (missing buffer)
  "Offer to install the MISSING programs, then preview BUFFER."
  (let ((what (string-join missing " and ")))
    (if (and (not noninteractive)
             (y-or-n-p (format "FlashTeX: %s not found.  Install it now? " what)))
        (flashtex-install nil (lambda ()
                                (when (buffer-live-p buffer)
                                  (with-current-buffer buffer (flashtex-mode 1)))))
      (message "FlashTeX: %s not found; `M-x flashtex-install' installs it" what))))

;;;; Minor mode

(defun flashtex--main-file ()
  "The absolute name of the document the current buffer belongs to."
  (expand-file-name
   (if (fboundp 'TeX-master-file)
       (TeX-master-file "tex")
     (or buffer-file-name (user-error "Buffer is not visiting a file")))))

(defun flashtex--after-revert ()
  "Send the reverted buffer whole."
  (setq flashtex--tick nil)
  (flashtex--schedule flashtex--session))

(defun flashtex--detach ()
  "Detach the current buffer from its session, ending it when unused."
  (when-let* ((s flashtex--session))
    (setq flashtex--session nil)
    (unless (cl-some (lambda (buf) (and (not (eq buf (current-buffer)))
                                        (eq (buffer-local-value 'flashtex--session buf) s)))
                     (buffer-list))
      (flashtex--stop s))))

(defun flashtex--lighter ()
  "The mode line lighter: the number of errors of the last compile, if any."
  (let ((errors (and flashtex--session (flashtex--session-errors flashtex--session))))
    (if (and errors (> errors 0))
        (propertize (format " ⚡%d" errors) 'face 'error)
      " ⚡")))

(defvar-keymap flashtex-mode-map
  "C-c C-v" #'flashtex-forward-search
  "C-c C-x" #'flashtex-menu)

;;;###autoload
(define-minor-mode flashtex-mode
  "Live preview of the current LaTeX document through FlashTeX.
\\<flashtex-mode-map>\\[flashtex-forward-search] shows the text at point in the
viewer; Ctrl+click in the viewer shows the source of the text clicked.
\\[flashtex-menu] opens a menu of the preview and its options."
  :lighter (:eval (flashtex--lighter))
  (if (and flashtex-mode (flashtex--missing))
      (progn
        (setq flashtex-mode nil)
        (flashtex--offer-install (flashtex--missing) (current-buffer)))
    (if flashtex-mode
        (let ((main (flashtex--main-file)))
          (setq flashtex--session (or (gethash main flashtex--sessions)
                                      (flashtex--start main)))
          (unless (flashtex--relative flashtex--session buffer-file-name)
            (message "FlashTeX: %s is outside of the project directory" buffer-file-name))
          (setq flashtex--tick nil)
          (add-hook 'before-change-functions #'flashtex--before-change nil t)
          (add-hook 'after-change-functions #'flashtex--after-change nil t)
          (add-hook 'after-revert-hook #'flashtex--after-revert nil t)
          (add-hook 'kill-buffer-hook #'flashtex--detach nil t)
          (add-hook 'kill-emacs-hook #'flashtex--stop-all)
          (flashtex--open-viewer flashtex--session)
          (flashtex--schedule flashtex--session))
      (remove-hook 'before-change-functions #'flashtex--before-change t)
      (remove-hook 'after-change-functions #'flashtex--after-change t)
      (remove-hook 'after-revert-hook #'flashtex--after-revert t)
      (remove-hook 'kill-buffer-hook #'flashtex--detach t)
      (flashtex-preview-mode -1)
      (flashtex--detach))))

;;;###autoload
(defun flashtex-attach ()
  "Enable `flashtex-mode' when the document of this buffer has a session.
Meant for `hack-local-variables-hook', so that chapters opened while a
document is previewed join its preview once `TeX-master' is known."
  (when (and buffer-file-name (not flashtex-mode)
             (> (hash-table-count flashtex--sessions) 0)
             (derived-mode-p 'LaTeX-mode 'latex-mode)
             (gethash (ignore-error user-error (flashtex--main-file)) flashtex--sessions))
    (flashtex-mode 1)))

(provide 'flashtex)

;;; flashtex.el ends here

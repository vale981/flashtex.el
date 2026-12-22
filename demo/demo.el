;;; demo.el --- Play the features of flashtex.el, for recording  -*- lexical-binding: t; -*-

;;; Commentary:

;; emacs -Q -l demo/demo.el opens a copy of demo/demo.tex with a live
;; preview.  Place the viewer beside Emacs, start the screen recorder, and
;; M-x flashtex-demo plays a scene, M-x flashtex-demo-all all of them: a
;; scene resets the document, names itself in the header line, and types
;; and moves as a person would, so the previews react as they do in use.  M-x flashtex-demo-stop stops it, and
;; `flashtex-demo-pace' sets its speed.
;;
;; Scenes switch the previews through C-c C-x, `flashtex-menu', so the
;; recording shows the menu.  The viewer's own keys (search with /,
;; Ctrl+click) need a person: a scene here cannot press keys in another
;; window.

;;; Code:

(require 'cl-lib)
(load (expand-file-name "../flashtex.el" (file-name-directory (or load-file-name buffer-file-name)))
      nil t)
(declare-function flashtex-mode "flashtex")
(declare-function flashtex-preview-mode "flashtex")

(defvar flashtex-demo-typing-delay 0.03
  "Seconds between the characters a scene types.")

(defvar flashtex-demo-pace 0.5
  "The factor of the scenes' pauses: smaller plays faster.")

(defconst flashtex-demo--source
  (expand-file-name "demo.tex" (file-name-directory (or load-file-name buffer-file-name)))
  "The demo document; scenes play on a copy of it.")

(defconst flashtex-demo-scenes
  '((typing
     "Typing: the viewer follows every keystroke"
     (find "drawn in Figure~\\ref{fig:modes}.")
     (type " The fundamental mode, $n = 1$, has no node between the ends.")
     (pause 3))
    (forward-search
     "C-c C-v shows the text at point in the viewer"
     (find "Section~\\ref{sec:waves} has") (keys "C-c C-v") (pause 2.5)
     (find "\\omega_n^2") (keys "C-c C-v") (pause 2.5)
     (find "Waves on a") (keys "C-c C-v") (pause 2.5))
    (menu
     "C-c C-x: the preview and its options, with their values"
     (menu "k" "k" "k"))
    (formulas
     "C-c C-x p: formulas typeset in the buffer, the one at point with its source"
     (menu "p") (pause 2)
     (find "c k_n") (pause 1.5)
     (type " = n\\pi c/L") (pause 1.5)
     (find "drawn in") (pause 1.5)
     (find "\\mu L \\omega_n^2") (pause 1)
     (type " = \\frac{\\pi^2 n^2 T}{4 L}") (pause 1.5)
     (find "\\end{figure}\n") (pause 3))
    (figures
     "Figures, typeset in the buffer too"
     (menu "p") (pause 2)
     (find "fixed at both ends") (pause 1)
     (type ", plucked at a quarter") (pause 1.5)
     (find "\\end{figure}\n") (pause 3))
    (document
     "C-c C-x t: the whole document typeset, and the paragraph at point beside its source"
     (menu "t") (pause 2)
     (find "drawn in Figure~\\ref{fig:modes}.") (pause 1.5)
     (type " Higher modes have more nodes.") (pause 1.5)
     (find "\\end{figure}\n") (pause 3))
    (references
     "C-c C-x r c: references and citations, as the document numbers them"
     (menu "p" "r" "c") (pause 2)
     (find "drawn in Figure~\\ref{fig:modes}.")
     (type " Lamport explains the rest~\\cite{lamport}.") (pause 1.5)
     (find "\\end{figure}\n") (pause 3))
    (scale
     "The images follow the size of the text, and C-c C-x s scales them"
     (menu "t") (pause 2)
     (keys "C-x C-=") (pause 2) (keys "C-x C-=") (pause 2.5) (keys "C-x C-0") (pause 2)
     (keys "C-c C-x") (pause 1.5) (keys "s 1 . 4 RET")
     (pause 2.5) (keys "C-g") (pause 1)))
  "The scenes: (NAME CAPTION STEP...).  A step is (find STRING), which
puts point after STRING, (type STRING), (keys KEYS), (menu KEY...), which
presses KEYS in `flashtex-menu', (pause SECONDS) or (do FORM).")

(defvar flashtex-demo--buffer nil
  "The buffer the scenes play in.")

(defvar flashtex-demo--timer nil
  "The timer of the next step.")

(defvar flashtex-demo--queue nil
  "The scenes `flashtex-demo-all' plays after the current one.")

(defun flashtex-demo--reset ()
  "Put the demo buffer back to the demo document, without previews."
  (with-current-buffer flashtex-demo--buffer
    (flashtex-preview-mode -1)
    (kill-local-variable 'flashtex-preview-kinds)
    (custom-reevaluate-setting 'flashtex-preview-scale)
    (custom-reevaluate-setting 'flashtex-crop)
    (text-scale-set 0)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert-file-contents flashtex-demo--source))
    (set-buffer-modified-p nil)
    (goto-char (point-min))
    (setq header-line-format nil)))

(defun flashtex-demo--steps (steps)
  "STEPS with each (type STRING) split into a step per character, and each
\(menu KEY...) into the steps that press them in `flashtex-menu'."
  (cl-loop for step in steps
           append (pcase step
                    (`(type ,string) (mapcar (lambda (c) (list 'char c)) string))
                    (`(menu . ,keys)
                     `((keys "C-c C-x") (pause 1.2)
                       ,@(cl-loop for key in keys append `((keys ,key) (pause 1.2)))
                       (keys "C-g")))
                    (_ (list step)))))

(defun flashtex-demo--play (steps)
  "Play the first of STEPS, and the rest after it, then the next scene of
`flashtex-demo-all'."
  (setq flashtex-demo--timer nil)
  (when (and (not steps) flashtex-demo--queue)
    (setq flashtex-demo--timer
          (run-with-timer (* 2 flashtex-demo-pace) nil
                          #'flashtex-demo--scene (pop flashtex-demo--queue))))
  (when steps
    (with-current-buffer flashtex-demo--buffer
      (let ((step (car steps)) (delay 0))
        (pcase step
          (`(find ,string)
           (goto-char (point-min))
           (search-forward string)
           (recenter)
           (run-hooks 'post-command-hook)
           (setq delay (* 0.8 flashtex-demo-pace)))
          (`(char ,c)
           ;; Not through the keymaps, whose bindings for $ or letters
           ;; (AUCTeX, evil, electric pairs) would change the text.
           (insert c)
           (run-hooks 'post-command-hook)
           (setq delay flashtex-demo-typing-delay))
          (`(keys ,keys) (execute-kbd-macro (kbd keys)))
          (`(pause ,seconds) (setq delay (* seconds flashtex-demo-pace)))
          (`(do ,form) (eval form t)))
        (setq flashtex-demo--timer
              (run-with-timer delay nil #'flashtex-demo--play (cdr steps)))))))

(defun flashtex-demo-stop ()
  "Stop the scene that plays."
  (interactive)
  (setq flashtex-demo--queue nil)
  (when flashtex-demo--timer
    (cancel-timer flashtex-demo--timer)
    (setq flashtex-demo--timer nil)))

(defun flashtex-demo (name)
  "Play the scene NAME of `flashtex-demo-scenes'."
  (interactive (list (intern (completing-read "Scene: " flashtex-demo-scenes nil t))))
  (flashtex-demo-stop)
  (flashtex-demo--scene name))

(defun flashtex-demo-all ()
  "Play all of `flashtex-demo-scenes', one after the other."
  (interactive)
  (flashtex-demo-stop)
  (setq flashtex-demo--queue (mapcar #'car (cdr flashtex-demo-scenes)))
  (flashtex-demo--scene (caar flashtex-demo-scenes)))

(defun flashtex-demo--scene (name)
  "Reset the document and play the scene NAME."
  (pcase-let ((`(,caption . ,steps) (alist-get name flashtex-demo-scenes)))
    (flashtex-demo--reset)
    (switch-to-buffer flashtex-demo--buffer)
    (setq header-line-format (propertize (concat " " caption) 'face 'bold))
    (flashtex-demo--play (cons '(pause 2) (flashtex-demo--steps steps)))))

(let* ((dir (make-temp-file "flashtex-demo-" t))
       (file (expand-file-name "demo.tex" dir)))
  (copy-file flashtex-demo--source file)
  (setq flashtex-demo--buffer (find-file file))
  (delete-other-windows)
  (flashtex-mode 1))

;;; demo.el ends here

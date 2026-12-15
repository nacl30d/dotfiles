;;; claude-code-ide-switch.el --- Switch Claude Code sessions in one side window -*- lexical-binding: t; -*-
;;; Commentary:
;; claude-code-ide はセッションごとに別の side-window slot を割り当てるため、
;; 複数のセッションが同じ side に積み重なって狭くなる。
;; `claude-code-ide-switch-single-window-mode' で全セッションを slot 0 に寄せ、
;; 1 つの side window の中でセッションを入れ替える。入れ替えには
;; `claude-code-ide-switch-session' か `claude-code-ide-switch-source' を使う。
;;; Code:

(require 'claude-code-ide)
(require 'consult)

(defvar ghostel-program-status)
(declare-function ghostel-status-label "ghostel-status" (records))
(declare-function ghostel--adjust-size "ghostel" (window &optional force))
(declare-function ghostel-send-key "ghostel" (key-name &optional mods))
(declare-function ghostel-force-redraw "ghostel" ())

(defun claude-code-ide-switch--slot-zero (buffer)
  "Move the session of BUFFER to side-window slot 0."
  ;; slot は作成時に割り当てられるため、表示の直前に書き換えないと
  ;; mode を有効にする前から開いていたセッションが別の窓に出る。
  (when-let* ((session (claude-code-ide--buffer-session buffer)))
    (setf (claude-code-ide-mcp-session-window-slot session) 0)))

(defun claude-code-ide-switch--session-buffer-p (buffer-or-name &optional _action)
  "Return non-nil if BUFFER-OR-NAME is a Claude Code session buffer."
  (when-let* ((buffer (get-buffer buffer-or-name)))
    (claude-code-ide--buffer-session buffer)))

(defun claude-code-ide-switch--display-action (buffer _alist)
  "Display action showing BUFFER in the Claude Code side window."
  ;; claude-code-ide はこの関数の中で `display-buffer-alist' を丸ごと束縛し直すため、
  ;; ここから再びこの規則に入ることはない。
  (claude-code-ide--display-buffer-in-side-window buffer))

(defconst claude-code-ide-switch--display-rule
  '(claude-code-ide-switch--session-buffer-p
    claude-code-ide-switch--display-action)
  "`display-buffer-alist' entry routing session buffers to the side window.")

;;;###autoload
(define-minor-mode claude-code-ide-switch-single-window-mode
  "Display every Claude Code session in the same side-window slot.
Emacs reuses a side window of the same slot even when it is dedicated,
so the session buffers replace each other instead of stacking.  Session
buffers displayed by other commands, such as `ghostel-status-next', go
to that side window too."
  :global t
  :group 'claude-code-ide
  (if claude-code-ide-switch-single-window-mode
      (progn
        (advice-add 'claude-code-ide--display-buffer-in-side-window :before
                    #'claude-code-ide-switch--slot-zero)
        (add-to-list 'display-buffer-alist claude-code-ide-switch--display-rule))
    (advice-remove 'claude-code-ide--display-buffer-in-side-window
                   #'claude-code-ide-switch--slot-zero)
    (setq display-buffer-alist
          (delete claude-code-ide-switch--display-rule display-buffer-alist))))

(defvar claude-code-ide-switch--all-projects nil
  "Non-nil makes `claude-code-ide-switch-source' list every project's sessions.")

(defun claude-code-ide-switch--buffer-names ()
  "Return the names of live Claude Code buffers in scope."
  ;; consult は :items を遅延評価し、ミニバッファ内で呼ぶことがある。
  (with-current-buffer (window-buffer (or (minibuffer-selected-window)
                                          (selected-window)))
    (mapcar #'buffer-name
            (seq-filter #'buffer-live-p
                        (mapcar #'claude-code-ide-mcp-session-buffer
                                (if claude-code-ide-switch--all-projects
                                    (claude-code-ide-mcp--active-sessions)
                                  (claude-code-ide-mcp--sessions-for-project
                                   (claude-code-ide--get-working-directory))))))))

(defun claude-code-ide-switch--display (name)
  "Display the Claude Code buffer NAME in its side window and select it."
  ;; `switch-to-buffer' だと side window ではなく選択中の窓に表示される。
  (when-let* ((window (claude-code-ide--display-buffer-in-side-window
                       (get-buffer name))))
    (select-window window)))

(defun claude-code-ide-switch--annotate (name)
  "Return the program status the CLI in buffer NAME reported over OSC 7501."
  (when-let* ((buffer (get-buffer name))
              ((boundp 'ghostel-program-status))
              (records (buffer-local-value 'ghostel-program-status buffer))
              (label (ghostel-status-label records)))
    (concat label
            (when-let* ((msg (plist-get (cdr (assoc "" records)) :msg)))
              (propertize (concat "  " msg) 'face 'completions-annotations)))))

(defvar claude-code-ide-switch-source
  `( :name     "Claude Code"
     :narrow   ?a
     :category buffer
     :face     consult-buffer
     :history  buffer-name-history
     :items    ,#'claude-code-ide-switch--buffer-names
     :annotate ,#'claude-code-ide-switch--annotate
     :action   ,#'claude-code-ide-switch--display)
  "Consult source of the current project's Claude Code sessions.")

;;;###autoload
(defun claude-code-ide-switch-session (&optional all-projects)
  "Show a Claude Code session of the current project in its side window.
With prefix argument ALL-PROJECTS, choose among every project's sessions."
  (interactive "P")
  (let ((claude-code-ide-switch--all-projects all-projects))
    (consult--multi '(claude-code-ide-switch-source)
                    :prompt "Claude session: "
                    :sort nil
                    :require-match t)))

;;;###autoload
(defun claude-code-ide-switch-session-all ()
  "Show a Claude Code session of any project in its side window."
  (interactive)
  (claude-code-ide-switch-session t))

(defun claude-code-ide-switch--session-window ()
  "Return the selected window if it shows a session, else a visible session window."
  (if (claude-code-ide--buffer-session (window-buffer))
      (selected-window)
    (seq-find (lambda (window)
                (claude-code-ide--buffer-session (window-buffer window)))
              (window-list nil 'nomini))))

;;;###autoload
(defun claude-code-ide-switch-redraw ()
  "Make the visible Claude Code session repaint at its window's current size."
  (interactive)
  (let ((window (or (claude-code-ide-switch--session-window)
                    (user-error "No Claude Code session is visible"))))
    (with-current-buffer (window-buffer window)
      (ghostel--adjust-size window t)
      ;; 端末サイズが変わらない ioctl ではカーネルが SIGWINCH を送らず、CLI は
      ;; 描き直さない。meta+l は ~/.claude/keybindings.json で app:redraw に割り当てている。
      (ghostel-send-key "l" "meta")
      (ghostel-force-redraw))))

(provide 'claude-code-ide-switch)
;;; claude-code-ide-switch.el ends here

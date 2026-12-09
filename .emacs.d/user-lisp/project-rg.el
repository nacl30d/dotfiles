;;; project-rg.el --- List files of marker-only projects with ripgrep -*- lexical-binding: t; -*-
;;; Commentary:
;; VCS バックエンドのない vc プロジェクト（`project-vc-extra-root-markers' のみで
;; 検出されたもの）では、project.el は find で全走査し、配下の子リポジトリの
;; .gitignore を読まない。ripgrep は各子リポジトリの .gitignore を反映するので、
;; その場合に限り `project-files' を置き換える。
;;; Code:

(require 'project)

(defun project-rg--files (dir ignores)
  "Return absolute paths of files under DIR listed by ripgrep, excluding IGNORES."
  (let ((default-directory (file-name-as-directory (expand-file-name dir))))
    (with-temp-buffer
      ;; 終了コードは見ない。読めないファイルがあると 2 を返すが、出力は有効である。
      (apply #'call-process "rg" nil '(t nil) nil
             "--files" "--hidden" "--null" "--glob" "!.git/"
             (mapcan (lambda (i) (list "--glob" (concat "!" i))) ignores))
      (mapcar (lambda (f) (concat default-directory f))
              (split-string (buffer-string) "\0" t)))))

(cl-defmethod project-files :around ((project (head vc)) &optional dirs)
  (let ((root (project-root project)))
    (if (or (nth 1 project)
            (file-remote-p root)
            (not (executable-find "rg")))
        (cl-call-next-method)
      (mapcan
       (lambda (dir)
         (if (and (file-in-directory-p dir root)
                  (not (vc-responsible-backend dir 'no-error)))
             (project-rg--files
              dir (project--value-in-dir 'project-vc-ignores dir nil))
           (cl-call-next-method project (list dir))))
       (or dirs (list root))))))

(provide 'project-rg)
;;; project-rg.el ends here

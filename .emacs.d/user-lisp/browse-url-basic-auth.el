;;; browse-url-basic-auth.el --- Open Basic-auth pages with credentials from auth-source -*- lexical-binding: t; -*-

;;; Commentary:

;; `browse-url-basic-auth' opens a URL as https://<user>:<password>@<host>/..., so
;; the browser skips the Basic-auth dialog.  Credentials come from the
;; auth-source entry for the host whose port is `browse-url-basic-auth-port':
;;
;;   machine stg.example.com port basic-auth login USER password PASS
;;
;; In Org, write [[basic-auth:https://stg.example.com/path]] to open a link
;; this way.  Other links never touch auth-source; the link is exported as a
;; plain https link.
;;
;; Chromium-based browsers honour embedded credentials only for top-level
;; navigation, which is exactly what `browse-url' does.

;;; Code:

(require 'auth-source)
(require 'browse-url)
(require 'seq)
(require 'url-parse)
(require 'url-util)

(defgroup browse-url-basic-auth nil
  "Open Basic-auth pages with credentials from auth-source."
  :group 'browse-url)

(defcustom browse-url-basic-auth-port "basic-auth"
  "Port value that marks an auth-source entry as Basic-auth credentials.
Matching on the host alone is not enough: entries without a port match
any port, and their secrets may be meant for something other than the
browser."
  :type 'string)

(defcustom browse-url-basic-auth-sources '("~/.authinfo.gpg")
  "Value of `auth-sources' used when looking up Basic-auth credentials.
The global value is not used because it may contain backends such as
gh-cli, which spawn a process on every lookup and answer for github.com
with an API token."
  :type '(repeat file))

(defcustom browse-url-basic-auth-browser-function
  #'browse-url-default-browser
  "Function that opens the URL once credentials are embedded."
  :type 'function)

(defun browse-url-basic-auth--entry (host)
  "Return the auth-source entry marked for Basic auth for HOST, or nil."
  ;; Without :max, only the first match is returned, which may be an
  ;; unmarked entry for the same host.
  (seq-find (lambda (entry)
              (equal (plist-get entry :port) browse-url-basic-auth-port))
            (let ((auth-sources browse-url-basic-auth-sources))
              (auth-source-search :host host
                                  :port browse-url-basic-auth-port
                                  :require '(:user :secret)
                                  :max most-positive-fixnum))))

(defun browse-url-basic-auth--embed (url)
  "Return URL with the Basic-auth credentials for its host embedded."
  (let* ((parsed (url-generic-parse-url url))
         (host (url-host parsed)))
    (unless (member (url-type parsed) '("http" "https"))
      (user-error "Not an http(s) URL: %s" url))
    (let* ((entry (or (browse-url-basic-auth--entry host)
                      (user-error "No Basic-auth entry in auth-source for %s"
                                  host)))
           (secret (plist-get entry :secret)))
      (setf (url-user parsed) (url-hexify-string (plist-get entry :user))
            (url-password parsed) (url-hexify-string
                                   (if (functionp secret) (funcall secret) secret))))
    (url-recreate-url parsed)))

;;;###autoload
(defun browse-url-basic-auth (url &rest args)
  "Open URL with Basic-auth credentials taken from auth-source.
ARGS are passed to `browse-url-basic-auth-browser-function'."
  (interactive (browse-url-interactive-arg "URL: "))
  (apply browse-url-basic-auth-browser-function
         (browse-url-basic-auth--embed url) args))

(defun browse-url-basic-auth--org-follow (path _arg)
  "Open the basic-auth: link PATH."
  (browse-url-basic-auth path))

(defun browse-url-basic-auth--org-export (path description backend _info)
  "Export the basic-auth: link PATH with DESCRIPTION as a plain link for BACKEND."
  (let ((description (or description path)))
    ;; md is derived from html, so it has to be tested first.
    (cond
     ((org-export-derived-backend-p backend 'md)
      (format "[%s](%s)" description path))
     ((org-export-derived-backend-p backend 'html)
      (format "<a href=\"%s\">%s</a>" path description))
     ((org-export-derived-backend-p backend 'latex)
      (format "\\href{%s}{%s}" path description))
     ((equal description path) path)
     (t (format "%s (%s)" description path)))))

(declare-function org-link-set-parameters "ol")
(declare-function org-export-derived-backend-p "ox")

(with-eval-after-load 'ol
  (org-link-set-parameters "basic-auth"
                           :follow #'browse-url-basic-auth--org-follow
                           :export #'browse-url-basic-auth--org-export))

(provide 'browse-url-basic-auth)
;;; browse-url-basic-auth.el ends here

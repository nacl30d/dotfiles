;;; japanese-holidays.el --- Japanese holidays from the Cabinet Office CSV -*- lexical-binding: t; -*-
;;; Commentary:

;; 内閣府「国民の祝日について」の CSV を祝日の典拠とする。
;; 祝日法の規定から計算しないのは、春分・秋分の日が前年 2 月の官報で決まり、
;; 臨時の休日も法律ごとに定められるため、計算では公式の日付と一致しないことがあるからである。

;;; Code:

(require 'cl-lib)
(require 'time-date)
(require 'url)

(defgroup japanese-holidays nil
  "Japanese holidays published by the Cabinet Office."
  :group 'calendar)

(defcustom japanese-holidays-url
  "https://www8.cao.go.jp/chosei/shukujitsu/syukujitsu.csv"
  "URL of the holiday CSV published by the Cabinet Office."
  :type 'string)

(defcustom japanese-holidays-cache-file (locate-user-emacs-file "syukujitsu.csv")
  "File that keeps the downloaded holiday CSV."
  :type 'file)

(defcustom japanese-holidays-max-age (* 30 24 60 60)
  "Seconds after which the cached CSV is downloaded again.
The Cabinet Office adds the next year's holidays every February."
  :type 'integer)

(defvar japanese-holidays--table nil
  "Hash table from \"YYYY-MM-DD\" to holiday name.")

(defvar japanese-holidays--last-year nil
  "Last year covered by the CSV, as \"YYYY\".
The CSV lists every holiday of a year at once, so the days after the last
holiday of that year are covered too.")

(defvar japanese-holidays--loaded-at nil)

(defun japanese-holidays--parse (bytes)
  "Return a hash table of holidays in the raw CSV BYTES."
  (let ((table (make-hash-table :test #'equal)))
    (with-temp-buffer
      (insert (decode-coding-string bytes 'japanese-shift-jis))
      (goto-char (point-min))
      (while (re-search-forward
              "^\\([0-9]\\{4\\}\\)/\\([0-9]\\{1,2\\}\\)/\\([0-9]\\{1,2\\}\\),\\([^\r\n]*\\)" nil t)
        (puthash (format "%s-%02d-%02d" (match-string 1)
                         (string-to-number (match-string 2))
                         (string-to-number (match-string 3)))
                 (match-string 4)
                 table)))
    table))

(defun japanese-holidays--read-bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defvar url-http-response-status)

(defun japanese-holidays--download ()
  "Download the CSV into `japanese-holidays-cache-file'."
  (let ((buffer (url-retrieve-synchronously japanese-holidays-url t t 30)))
    (unless buffer
      (error "Failed to download %s" japanese-holidays-url))
    (unwind-protect
        (with-current-buffer buffer
          (unless (eql url-http-response-status 200)
            (error "Failed to download %s: HTTP %s" japanese-holidays-url url-http-response-status))
          (goto-char (point-min))
          (re-search-forward "\r?\n\r?\n")
          (let ((bytes (buffer-substring-no-properties (point) (point-max))))
            ;; メンテナンス中の HTML 等をキャッシュして祝日を失わないよう、解析できたものだけを保存する。
            (when (zerop (hash-table-count (japanese-holidays--parse bytes)))
              (error "No holidays found in %s" japanese-holidays-url))
            (let ((coding-system-for-write 'no-conversion))
              (write-region bytes nil japanese-holidays-cache-file nil 'silent))))
      (kill-buffer buffer))))

(defun japanese-holidays--stale-p (file)
  (or (not (file-exists-p file))
      (time-less-p japanese-holidays-max-age
                   (time-since (file-attribute-modification-time (file-attributes file))))))

(defun japanese-holidays--ensure ()
  "Load the holidays, downloading the CSV when the cache is missing or stale."
  (when (or (null japanese-holidays--table)
            (time-less-p japanese-holidays-max-age (time-since japanese-holidays--loaded-at)))
    (let ((file japanese-holidays-cache-file))
      (when (japanese-holidays--stale-p file)
        (condition-case err
            (japanese-holidays--download)
          (error
           (unless (file-exists-p file)
             (signal (car err) (cdr err)))
           (message "japanese-holidays: using the old cache: %s" (error-message-string err)))))
      (let ((table (japanese-holidays--parse (japanese-holidays--read-bytes file))))
        (setq japanese-holidays--table table
              japanese-holidays--last-year (substring (car (sort (hash-table-keys table) #'string>)) 0 4)
              japanese-holidays--loaded-at (current-time))))))

(defun japanese-holidays-name (&optional time)
  "Return the holiday name of the day of TIME, or nil if it is not a holiday.
TIME defaults to the current time.  Signal an error for a year after the
last one in the CSV, since its holidays cannot be told from working days."
  (japanese-holidays--ensure)
  (when (string< japanese-holidays--last-year (format-time-string "%Y" time))
    (error "No holiday data after %s" japanese-holidays--last-year))
  (gethash (format-time-string "%F" time) japanese-holidays--table))

(defun japanese-holidays-business-day-p (&optional time)
  "Return non-nil if the day of TIME is neither a weekend nor a holiday."
  (not (or (memq (decoded-time-weekday (decode-time time)) '(0 6))
           (japanese-holidays-name time))))

(defun japanese-holidays-add-business-days (days &optional time)
  "Return the time DAYS business days after TIME.
TIME defaults to the current time, and DAYS must be positive."
  (cl-check-type days (integer 1 *))
  (let ((decoded (decode-time time)))
    (while (> days 0)
      (setq decoded (decoded-time-add decoded (make-decoded-time :day 1)))
      (when (japanese-holidays-business-day-p (encode-time decoded))
        (setq days (1- days))))
    (encode-time decoded)))

(declare-function holiday-filter-visible-calendar "holidays" (hlist))

;;;###autoload
(defun japanese-holidays-calendar-holidays ()
  "Return the holidays in the visible calendar, for `calendar-holidays'.
Use it as (japanese-holidays-calendar-holidays) in `calendar-holidays'."
  (japanese-holidays--ensure)
  (let (holidays)
    (maphash (lambda (date name)
               (push (list (list (string-to-number (substring date 5 7))
                                 (string-to-number (substring date 8 10))
                                 (string-to-number (substring date 0 4)))
                           name)
                     holidays))
             japanese-holidays--table)
    (holiday-filter-visible-calendar holidays)))

(provide 'japanese-holidays)
;;; japanese-holidays.el ends here

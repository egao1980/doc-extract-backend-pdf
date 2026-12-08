(in-package #:doc-extract-backend-pdf)

(define-condition pdf-page-not-found (doc-extract-error)
  ((index :initarg :index :reader pdf-page-not-found-index)
   (page-count :initarg :page-count :reader pdf-page-not-found-page-count))
  (:documentation "RENDER-PAGE was given a page INDEX at or past PAGE-COUNT.")
  (:report (lambda (c s)
             (format s "PDF page index ~D is out of range (~D page~:P)"
                     (pdf-page-not-found-index c)
                     (pdf-page-not-found-page-count c)))))

(define-condition pdfium-not-loaded (doc-extract-unsupported)
  ()
  (:documentation "libpdfium is not loaded. MESSAGE, when given, is the detail
(the PDFium call that needed it).")
  (:report (lambda (c s)
             (let ((format (doc-extract-error-format c))
                   (detail (doc-extract-error-message c)))
               (write-string "libpdfium is not loaded" s)
               (when (or format detail)
                 (format s " (~@[~a~]~:[~;: ~]~@[~a~])"
                         format (and format detail) detail))))))

(define-condition pdf-password-error (doc-extract-error)
  ((password-supplied-p :initarg :password-supplied-p :initform nil
                        :reader pdf-password-supplied-p))
  (:documentation "The PDF is encrypted and the password is missing
(PDF-PASSWORD-SUPPLIED-P false) or wrong (true). Restart USE-PASSWORD loads
it again with another password.")
  (:report (lambda (c s)
             (format s "doc-extract error (PDF): ~:[a password is required~;wrong password~] (failed to load PDF (password))"
                     (pdf-password-supplied-p c)))))

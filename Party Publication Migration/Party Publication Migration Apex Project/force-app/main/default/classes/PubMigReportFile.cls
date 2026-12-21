/**
 * Saves a report's CSV as a File (ContentVersion) owned by the running user, so the result is kept even when the
 * report email never arrives (W-25044192). sendEmail can succeed and the mail still be dropped later, for example
 * in a sandbox with deliverability "System email only" or an org whose sender domain isn't verified; the code
 * can't detect that. Used by the pre-flight report and the duplicate report. 1 DML. Never throws.
 */
public without sharing class PubMigReportFile {

    @TestVisible
    private static Boolean failForTest = false;

    public class Saved {
        /** null if the File wasn't saved */
        public Id contentVersionId;
        /** One line for the email body: where the File is, or why it wasn't saved. */
        public String note;
    }

    public static Saved save(String title, String fileName, String body) {
        Saved s = new Saved();
        try {
            if (failForTest) {
                throw new IllegalArgumentException('test-only failure');
            }
            if (!Schema.SObjectType.ContentVersion.isCreateable()) {
                s.note = notSaved('the running user can\'t create Files');
                return s;
            }
            ContentVersion cv = new ContentVersion(Title = title, PathOnClient = fileName, VersionData = Blob.valueOf(body));
            insert cv; // owned by the running user, in their own Files library
            s.contentVersionId = cv.Id;
            s.note = 'The CSV is also saved in Files (Owned by Me) as "' + title + '" (ContentVersion ' + cv.Id + ').';
        } catch (Exception e) {
            s.note = notSaved(e.getMessage());
        }
        return s;
    }

    private static String notSaved(String reason) {
        return 'The CSV could not be saved as a File (' + reason + '). It is also written to the debug log.';
    }
}

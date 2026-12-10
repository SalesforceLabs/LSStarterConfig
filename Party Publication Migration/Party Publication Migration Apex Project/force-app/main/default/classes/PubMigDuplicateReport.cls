/**
 * Duplicate report over Publications (W-25044192, D8). Read-only on your data: the one record it creates is the
 * CSV File for the running user (PubMigReportFile), so the report is kept even if the email never arrives.
 * Looks at every Publication, whoever created it (by hand, an import, or this migration), and emails the running
 * user a CSV of likely duplicates:
 *
 *   DUPLICATE_DOI          two or more Publications have the same DOI, compared without https://doi.org/ or doi:
 *                          and ignoring case. The migration fails papers with this DOI (AMBIGUOUS_EXISTING_PUBLICATION)
 *                          until they are merged.
 *   DUPLICATE_EXTERNAL_ID  two or more Publications have the same External Identifier. Always listed, whatever
 *                          MATCH_EXISTING_BY_EXTERNAL_ID is set to (D13); the switch only controls linking.
 *   POSSIBLE_DUPLICATE     same Title (ignoring case and punctuation) and Publication Date, and at least one of them
 *                          has no DOI or External Identifier (D12). Review only. Publications with the same Title +
 *                          Date that share an identifier are already listed above; ones with different identifiers
 *                          are treated as different papers and not listed.
 *
 * Per chunk: 1 SOQL (other Publications with the chunk's identifiers), no DML. Rows arrive ordered by
 * PublishedDate, so Title + Date groups are complete when the date changes (keeps heap bounded).
 * finish(): 1 DML (the CSV File).
 *
 * Run (Anonymous Apex):  PubMigDuplicateReport.run();
 */
public without sharing class PubMigDuplicateReport implements Database.Batchable<SObject>, Database.Stateful {

    public static final String DUPLICATE_DOI = 'DUPLICATE_DOI';
    public static final String DUPLICATE_EXTERNAL_ID = 'DUPLICATE_EXTERNAL_ID';
    public static final String POSSIBLE_DUPLICATE = 'POSSIBLE_DUPLICATE';
    public static final Integer MAX_FINDINGS = 2000;
    public static final Integer CHUNK_SIZE = 200;
    /** Name of the email attachment and of the saved File. */
    public static final String CSV_FILE_NAME = 'publication-duplicates.csv';
    private static final Integer MAX_IDS_PER_FINDING = 50;

    public class Finding {
        public String code;
        public String identifier;
        public String title;
        public Date publishedDate;
        public Integer count = 0;
        public Integer withoutIdentifier = 0;
        public List<Id> publicationIds = new List<Id>();
    }

    private class Member {
        final Id id;
        final Boolean hasIdentifier;
        Member(Id id, Boolean hasIdentifier) {
            this.id = id;
            this.hasIdentifier = hasIdentifier;
        }
    }

    private Date currentDate;
    private Map<String, List<Member>> currentBuckets = new Map<String, List<Member>>();
    private Map<String, String> currentTitles = new Map<String, String>();
    // Identifier groups already listed: a group's members can be in different chunks.
    private Set<String> reportedKeys = new Set<String>();
    @TestVisible
    private List<Finding> findings = new List<Finding>();
    @TestVisible
    private Integer findingsTotal = 0;
    @TestVisible
    private Integer publicationsRead = 0;
    @TestVisible
    private PubMigReportFile.Saved file;
    @TestVisible
    private String summary;

    public static Id run() {
        return Database.executeBatch(new PubMigDuplicateReport(), CHUNK_SIZE);
    }

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, Title, PublishedDate, DigitalObjectIdentifier, ExternalIdentifier
            FROM Publication
            ORDER BY PublishedDate, Id
        ]);
    }

    public void execute(Database.BatchableContext bc, List<Publication> scope) {
        PubMigExistingMatch.Request req = new PubMigExistingMatch.Request();
        for (Publication p : scope) {
            publicationsRead++;
            String doiKey = addIdentifier(req.doiByKey, DUPLICATE_DOI, p.DigitalObjectIdentifier);
            String extKey = addIdentifier(req.externalIdByKey, DUPLICATE_EXTERNAL_ID, p.ExternalIdentifier);

            if (p.PublishedDate != currentDate) {
                flush();
                currentDate = p.PublishedDate;
            }
            String titleKey = PubMigRules.norm(p.Title);
            if (!currentBuckets.containsKey(titleKey)) {
                currentBuckets.put(titleKey, new List<Member>());
                currentTitles.put(titleKey, p.Title);
            }
            currentBuckets.get(titleKey).add(new Member(p.Id, doiKey != null || extKey != null));
        }

        PubMigExistingMatch.Result found = PubMigExistingMatch.find(req);
        addIdentifierFindings(DUPLICATE_DOI, found.byDoi, req.doiByKey);
        addIdentifierFindings(DUPLICATE_EXTERNAL_ID, found.byExternalId, req.externalIdByKey);
    }

    /**
     * Adds a stored identifier to the request, keyed like the migration's group key, unless its group is already
     * listed. Returns the key, or null if the identifier is blank or a placeholder.
     */
    private String addIdentifier(Map<String, String> target, String code, String stored) {
        PubMigRules.RoutedIdentifier routed = PubMigRules.routeIdentifier(stored);
        if (routed == null) {
            return null;
        }
        String key = PubMigExistingMatch.keyOf(stored);
        if (!reportedKeys.contains(code + '|' + key)) {
            target.put(key, routed.value);
        }
        return key;
    }

    private void addIdentifierFindings(String code, Map<String, List<Id>> idsByKey, Map<String, String> valueByKey) {
        for (String key : idsByKey.keySet()) {
            List<Id> ids = idsByKey.get(key);
            String reportKey = code + '|' + key;
            if (ids.size() < 2 || reportedKeys.contains(reportKey)) {
                continue;
            }
            reportedKeys.add(reportKey);
            Finding f = new Finding();
            f.code = code;
            f.identifier = valueByKey.get(key);
            f.count = ids.size();
            for (Id i : ids) {
                if (f.publicationIds.size() < MAX_IDS_PER_FINDING) {
                    f.publicationIds.add(i);
                }
            }
            add(f);
        }
    }

    @TestVisible
    private void flush() {
        for (String titleKey : currentBuckets.keySet()) {
            List<Member> members = currentBuckets.get(titleKey);
            if (members.size() < 2) {
                continue;
            }
            Finding f = new Finding();
            f.code = POSSIBLE_DUPLICATE;
            f.title = currentTitles.get(titleKey);
            f.publishedDate = currentDate;
            for (Member m : members) {
                if (!m.hasIdentifier) {
                    f.withoutIdentifier++;
                }
            }
            if (f.withoutIdentifier == 0) {
                continue; // all have identifiers: same identifier is listed above, different ones are different papers
            }
            f.count = members.size();
            for (Member m : members) {
                if (f.publicationIds.size() < MAX_IDS_PER_FINDING) {
                    f.publicationIds.add(m.id);
                }
            }
            add(f);
        }
        currentBuckets.clear();
        currentTitles.clear();
    }

    private void add(Finding f) {
        findingsTotal++;
        if (findings.size() < MAX_FINDINGS) {
            findings.add(f);
        }
    }

    public void finish(Database.BatchableContext bc) {
        flush();
        String csv = toCsv();
        file = PubMigReportFile.save('Publication duplicate report ' + Datetime.now().format('yyyy-MM-dd HH:mm'), CSV_FILE_NAME, csv);
        summary = 'Publication duplicate report' + (bc == null ? '' : ' (job ' + bc.getJobId() + ')') + '\n\n' +
            'Publications read: ' + publicationsRead + '\n' +
            'Groups found: ' + findingsTotal + (findingsTotal > findings.size() ? ' (first ' + findings.size() + ' attached)' : '') + '\n' +
            file.note + '\n\n' +
            DUPLICATE_DOI + ': two or more Publications have the same DOI. The migration fails papers with this DOI\n' +
            '  until the Publications are merged into one.\n' +
            DUPLICATE_EXTERNAL_ID + ': two or more Publications have the same External Identifier.\n' +
            POSSIBLE_DUPLICATE + ': same Title + Date, and at least one has no identifier. Review only.\n\n' +
            'Nothing in your data was created, changed or deleted by this report (it only saves the CSV File).';
        System.debug(LoggingLevel.INFO, summary + '\n\n' + csv);
        try {
            Messaging.EmailFileAttachment attachment = new Messaging.EmailFileAttachment();
            attachment.setFileName(CSV_FILE_NAME);
            attachment.setContentType('text/csv');
            attachment.setBody(Blob.valueOf(csv));
            Messaging.SingleEmailMessage m = new Messaging.SingleEmailMessage();
            m.setTargetObjectId(UserInfo.getUserId());
            m.setSaveAsActivity(false);
            m.setSubject('Publication duplicate report: ' + findingsTotal + ' group(s) to review');
            m.setPlainTextBody(summary);
            m.setFileAttachments(new List<Messaging.EmailFileAttachment>{ attachment });
            Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ m });
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Duplicate report email not sent: ' + e.getMessage());
        }
    }

    @TestVisible
    private String toCsv() {
        List<String> lines = new List<String>{ 'Code,Identifier,Title,PublishedDate,Publications,WithoutIdentifier,PublicationIds' };
        for (Finding f : findings) {
            lines.add(String.join(new List<String>{
                f.code,
                csvEscape(f.identifier),
                csvEscape(f.title),
                f.publishedDate == null ? '' : String.valueOf(f.publishedDate),
                String.valueOf(f.count),
                String.valueOf(f.withoutIdentifier),
                String.join(f.publicationIds, ' ')
            }, ','));
        }
        return String.join(lines, '\n');
    }

    /** Quotes the value and defuses spreadsheet formulas, like the pre-flight report. */
    private static String csvEscape(String s) {
        if (s == null) {
            return '';
        }
        String value = s;
        if (value.length() > 0 && '=+-@\t\r'.contains(value.substring(0, 1))) {
            value = '\'' + value;
        }
        return '"' + value.replace('"', '""') + '"';
    }
}

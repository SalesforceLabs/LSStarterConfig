/**
 * Pre-flight report (design §3.4, §9, D7). Read-only on your data: the one record it creates is the CSV File for
 * the running user (PubMigReportFile), so the report is kept even if the email never arrives.
 *
 * Groups PartyPublication rows by normalized Title + PublicationDate and emails the running user a CSV of
 * groups the migration would split into more than one Publication:
 *
 *   MIXED_IDENTIFIER  some rows have a PublicationIdentifier and some don't (placeholders count as "don't").
 *                     They get different group keys, so they become separate Publications.
 *                     Fix: fill in the missing identifier before migrating.
 *   MULTIPLE_KEYS     same Title + Date, but the rows would still get more than one group key (different
 *                     identifiers, or different journal spelling). Often correct (e.g. an erratum with its
 *                     own DOI); review only.
 *
 * Papers that already exist as Publications the migration didn't create (W-25044192, D7). Checked for rows still
 * to be migrated whose group the migration hasn't linked to a Publication yet:
 *
 *   EXISTING_PUBLICATION  one Publication already has the row's DOI / External Identifier. Action "will link" if
 *                         that matching switch is on (PubMigConfig), "will duplicate" if it is off.
 *   AMBIGUOUS_EXISTING    two or more Publications have it and the switch is on: the rows will fail with
 *                         AMBIGUOUS_EXISTING_PUBLICATION. Merge the Publications first. (Switch off: reported as
 *                         EXISTING_PUBLICATION "will duplicate".)
 *   POSSIBLE_EXISTING     no identifier, but a Publication has the same Title (ignoring case and punctuation) and
 *                         Publication Date. Never linked automatically; review it. To link, copy the Publication's
 *                         DOI onto the PartyPublication records.
 *
 * Rows without PublicationDate are skipped (the migration fails them with MISSING_PUBLICATION_DATE).
 * Rows the customer set to Excluded are skipped too. A group is reported only if at least one of its rows
 * is still to be migrated (status blank or Failed): groups that are fully Migrated are history, but Migrated
 * rows still count toward a group, because a new row without an identifier next to Migrated rows with one
 * would create a second Publication. Before the tracking fields / log object exist, every row counts.
 *
 * Run (Anonymous Apex):  PubMigPreflightBatch.run();
 */
public without sharing class PubMigPreflightBatch implements Database.Batchable<SObject>, Database.Stateful {

    public static final String MIXED_IDENTIFIER = 'MIXED_IDENTIFIER';
    public static final String MULTIPLE_KEYS = 'MULTIPLE_KEYS';
    public static final String EXISTING_PUBLICATION = 'EXISTING_PUBLICATION';
    public static final String AMBIGUOUS_EXISTING = 'AMBIGUOUS_EXISTING';
    public static final String POSSIBLE_EXISTING = 'POSSIBLE_EXISTING';
    public static final String WILL_LINK = 'will link';
    public static final String WILL_DUPLICATE = 'will duplicate';
    public static final String WILL_FAIL = 'will fail: merge the Publications first';
    public static final String REVIEW = 'review';
    /** Rows per chunk: each DOI is searched in 7 spellings, so keep the bind lists small. */
    public static final Integer CHUNK_SIZE = 200;
    /** Name of the email attachment and of the saved File. */
    public static final String CSV_FILE_NAME = 'publication-migration-preflight.csv';
    public static final Integer MAX_FINDINGS = 2000;
    private static final Integer MAX_IDS_PER_FINDING = 20;

    public class Bucket {
        public String title;
        public Date publicationDate;
        public Integer withIdentifier = 0;
        public Integer withoutIdentifier = 0;
        public Integer rowsToMigrate = 0;
        public Set<String> groupKeys = new Set<String>();
        public List<Id> sampleIds = new List<Id>();
    }

    public class Finding {
        public String code;
        public Bucket bucket;
        /** EXISTING_PUBLICATION / AMBIGUOUS_EXISTING / POSSIBLE_EXISTING only */
        public String action;
        public List<Id> existingIds = new List<Id>();
        public Finding(String code, Bucket bucket) {
            this.code = code;
            this.bucket = bucket;
        }
    }

    // Buckets for the date currently being read. Rows arrive ordered by PublicationDate, so when the date
    // changes every bucket of the previous date is complete and can be evaluated (keeps heap bounded).
    private Date currentDate;
    private Map<String, Bucket> currentBuckets = new Map<String, Bucket>();
    // Where Migrated / Excluded rows are recorded (fields on PartyPublication or the log object). A custom
    // tracker that doesn't implement PubMigStatusReader counts as "no row has a status".
    private final PubMigStatusReader statusReader;
    // Finds Publications the migration already created (they aren't "existing" findings).
    private final PubMigTracker tracker;
    // Identifier keys / Title+Date buckets already reported: a paper's rows can span chunks.
    private Set<String> reportedExisting = new Set<String>();
    @TestVisible
    private List<Finding> findings = new List<Finding>();
    @TestVisible
    private Integer findingsTotal = 0;
    @TestVisible
    private Integer rowsRead = 0;
    @TestVisible
    private PubMigReportFile.Saved file;
    @TestVisible
    private String summary;

    public PubMigPreflightBatch() {
        this(PubMigConfig.tracker());
    }

    public PubMigPreflightBatch(PubMigTracker tracker) {
        this.tracker = tracker;
        this.statusReader = tracker instanceof PubMigStatusReader ? (PubMigStatusReader) tracker : null;
    }

    public static Id run() {
        return Database.executeBatch(new PubMigPreflightBatch(), CHUNK_SIZE);
    }

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, Title, PublicationDate, PublishedOn, PublicationIdentifier
            FROM PartyPublication
            WHERE PublicationDate != null
            ORDER BY PublicationDate, Id
        ]);
    }

    public void execute(Database.BatchableContext bc, List<PartyPublication> scope) {
        Map<Id, String> statusById = statusReader == null ? new Map<Id, String>() : statusReader.statusBySource(new Map<Id, PartyPublication>(scope).keySet());
        List<PartyPublication> toMigrate = new List<PartyPublication>();
        for (PartyPublication row : scope) {
            String status = statusById.get(row.Id);
            if (status == PubMigOutcome.STATUS_EXCLUDED) {
                continue; // never migrated, so it can't split a paper
            }
            rowsRead++;
            if (status != PubMigOutcome.STATUS_MIGRATED) {
                toMigrate.add(row);
            }
            if (row.PublicationDate != currentDate) {
                flush();
                currentDate = row.PublicationDate;
            }
            String titleKey = PubMigRules.norm(row.Title);
            Bucket b = currentBuckets.get(titleKey);
            if (b == null) {
                b = new Bucket();
                b.title = row.Title;
                b.publicationDate = row.PublicationDate;
                currentBuckets.put(titleKey, b);
            }
            if (status != PubMigOutcome.STATUS_MIGRATED) {
                b.rowsToMigrate++;
            }
            if (PubMigRules.routeIdentifier(row.PublicationIdentifier) == null) {
                b.withoutIdentifier++;
            } else {
                b.withIdentifier++;
            }
            b.groupKeys.add(PubMigRules.rawGroupKey(row.PublicationIdentifier, row.Title, row.PublicationDate, row.PublishedOn));
            if (b.sampleIds.size() < MAX_IDS_PER_FINDING) {
                b.sampleIds.add(row.Id);
            }
        }
        checkExisting(toMigrate);
    }

    // ---------------------------------------------------------------- existing Publications (D7)

    /** Up to 3 SOQL: Publications the migration created (tracker), same identifier, same Title + Date. */
    @TestVisible
    private void checkExisting(List<PartyPublication> rows) {
        if (rows.isEmpty()) {
            return;
        }
        Set<String> groupKeys = new Set<String>();
        for (PartyPublication row : rows) {
            groupKeys.add(PubMigRules.groupKey(row));
        }
        Map<String, Id> alreadyCreated = migrationPublications(groupKeys);

        Map<String, List<PartyPublication>> idRows = new Map<String, List<PartyPublication>>();
        Map<String, List<PartyPublication>> tdRows = new Map<String, List<PartyPublication>>();
        PubMigExistingMatch.Request req = new PubMigExistingMatch.Request();
        Set<String> titles = new Set<String>();
        Set<Date> dates = new Set<Date>();
        for (PartyPublication row : rows) {
            String key = PubMigRules.groupKey(row);
            if (alreadyCreated.containsKey(key)) {
                continue; // the migration links these rows to its own Publication
            }
            if (PubMigRules.routeIdentifier(row.PublicationIdentifier) != null) {
                if (!reportedExisting.contains(key)) {
                    PubMigExistingMatch.addIfEnabled(req, key, row.PublicationIdentifier, true, true); // both: "will duplicate" too
                    addTo(idRows, key, row);
                }
            } else {
                String bucket = titleDateKey(row.Title, row.PublicationDate);
                if (!reportedExisting.contains(bucket) && String.isNotBlank(row.Title)) {
                    addTo(tdRows, bucket, row);
                    titles.add(row.Title);
                    dates.add(row.PublicationDate);
                }
            }
        }

        if (!req.isEmpty()) {
            PubMigExistingMatch.Result found = PubMigExistingMatch.find(req);
            for (String key : idRows.keySet()) {
                List<Id> matches = found.matches(key);
                if (matches.isEmpty()) {
                    continue;
                }
                Boolean switchOn = req.doiByKey.containsKey(key) ? PubMigConfig.matchByDoi() : PubMigConfig.matchByExternalId();
                String code = EXISTING_PUBLICATION;
                String action = switchOn ? WILL_LINK : WILL_DUPLICATE;
                if (matches.size() > 1 && switchOn) {
                    code = AMBIGUOUS_EXISTING;
                    action = WILL_FAIL;
                }
                addExistingFinding(code, action, key, idRows.get(key), matches);
            }
        }

        if (!tdRows.isEmpty()) {
            Map<String, List<Id>> pubsByBucket = new Map<String, List<Id>>();
            for (Publication p : [
                SELECT Id, Title, PublishedDate FROM Publication
                WHERE Title IN :titles AND PublishedDate IN :dates
                ORDER BY CreatedDate, Id
            ]) {
                String bucket = titleDateKey(p.Title, p.PublishedDate);
                if (!pubsByBucket.containsKey(bucket)) {
                    pubsByBucket.put(bucket, new List<Id>());
                }
                pubsByBucket.get(bucket).add(p.Id);
            }
            for (String bucket : tdRows.keySet()) {
                if (pubsByBucket.containsKey(bucket)) {
                    addExistingFinding(POSSIBLE_EXISTING, REVIEW, bucket, tdRows.get(bucket), pubsByBucket.get(bucket));
                }
            }
        }
    }

    /** The tracker's lookup, or nothing before the tracking fields / log object exist (nothing migrated yet). */
    private Map<String, Id> migrationPublications(Set<String> groupKeys) {
        if (tracker == null) {
            return new Map<String, Id>();
        }
        try {
            return tracker.existingPublicationByGroupKey(groupKeys);
        } catch (QueryException e) {
            return new Map<String, Id>();
        }
    }

    private void addExistingFinding(String code, String action, String reportKey, List<PartyPublication> rows, List<Id> existingIds) {
        reportedExisting.add(reportKey);
        Bucket b = new Bucket();
        b.title = rows[0].Title;
        b.publicationDate = rows[0].PublicationDate;
        b.groupKeys = null;
        for (PartyPublication row : rows) {
            if (PubMigRules.routeIdentifier(row.PublicationIdentifier) == null) {
                b.withoutIdentifier++;
            } else {
                b.withIdentifier++;
            }
            if (b.sampleIds.size() < MAX_IDS_PER_FINDING) {
                b.sampleIds.add(row.Id);
            }
        }
        b.rowsToMigrate = rows.size();
        findingsTotal++;
        if (findings.size() < MAX_FINDINGS) {
            Finding f = new Finding(code, b);
            f.action = action;
            for (Id i : existingIds) {
                if (f.existingIds.size() < MAX_IDS_PER_FINDING) {
                    f.existingIds.add(i);
                }
            }
            findings.add(f);
        }
    }

    private static String titleDateKey(String title, Date d) {
        return PubMigRules.norm(title) + '|' + String.valueOf(d);
    }

    private static void addTo(Map<String, List<PartyPublication>> m, String key, PartyPublication row) {
        if (!m.containsKey(key)) {
            m.put(key, new List<PartyPublication>());
        }
        m.get(key).add(row);
    }

    @TestVisible
    private void flush() {
        for (Bucket b : currentBuckets.values()) {
            if (b.rowsToMigrate == 0) {
                continue; // nothing left to migrate in this group
            }
            String code = null;
            if (b.withIdentifier > 0 && b.withoutIdentifier > 0) {
                code = MIXED_IDENTIFIER;
            } else if (b.groupKeys.size() > 1) {
                code = MULTIPLE_KEYS;
            }
            if (code == null) {
                continue;
            }
            findingsTotal++;
            if (findings.size() < MAX_FINDINGS) {
                b.groupKeys = null; // not needed in the report; frees heap
                findings.add(new Finding(code, b));
            }
        }
        currentBuckets.clear();
    }

    public void finish(Database.BatchableContext bc) {
        flush();
        String csv = toCsv();
        file = PubMigReportFile.save('Publication migration pre-flight ' + Datetime.now().format('yyyy-MM-dd HH:mm'), CSV_FILE_NAME, csv);
        summary = 'Publication migration pre-flight report' + (bc == null ? '' : ' (job ' + bc.getJobId() + ')') + '\n\n' +
            'Rows read (with Publication Date): ' + rowsRead + '\n' +
            'Groups flagged: ' + findingsTotal + (findingsTotal > findings.size() ? ' (first ' + findings.size() + ' attached)' : '') + '\n' +
            file.note + '\n\n' +
            MIXED_IDENTIFIER + ': same Title + Date, but only some rows have a Publication Identifier. These would become\n' +
            '  separate Publications. Fill in the missing identifier on the listed records before migrating.\n' +
            MULTIPLE_KEYS + ': same Title + Date, but different identifiers or journal. Review only; often correct.\n' +
            EXISTING_PUBLICATION + ': a Publication not created by the migration already has this DOI / External Identifier.\n' +
            '  Action "' + WILL_LINK + '": the records will be linked to it. "' + WILL_DUPLICATE + '": the matching switch for that\n' +
            '  identifier is off (PubMigConfig), so a second Publication will be created.\n' +
            AMBIGUOUS_EXISTING + ': two or more Publications have the identifier. The records will fail until you merge them.\n' +
            POSSIBLE_EXISTING + ': no identifier, but a Publication has the same Title + Date. Never linked automatically;\n' +
            '  review it. To link, copy the Publication\'s DOI onto the listed records.\n\n' +
            'Groups whose records are all Migrated or Excluded are not reported.\n' +
            'Nothing in your data was created or changed by this report (it only saves the CSV File).';
        System.debug(LoggingLevel.INFO, summary + '\n\n' + csv);
        try {
            Messaging.EmailFileAttachment attachment = new Messaging.EmailFileAttachment();
            attachment.setFileName(CSV_FILE_NAME);
            attachment.setContentType('text/csv');
            attachment.setBody(Blob.valueOf(csv));
            Messaging.SingleEmailMessage m = new Messaging.SingleEmailMessage();
            m.setTargetObjectId(UserInfo.getUserId());
            m.setSaveAsActivity(false);
            m.setSubject('Publication migration pre-flight: ' + findingsTotal + ' group(s) to review');
            m.setPlainTextBody(summary);
            m.setFileAttachments(new List<Messaging.EmailFileAttachment>{ attachment });
            Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ m });
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Pre-flight email not sent: ' + e.getMessage());
        }
    }

    @TestVisible
    private String toCsv() {
        List<String> lines = new List<String>{ 'Code,Title,PublicationDate,RowsWithIdentifier,RowsWithoutIdentifier,RecordIds,Action,ExistingPublicationIds' };
        for (Finding f : findings) {
            lines.add(String.join(new List<String>{
                f.code,
                csvEscape(f.bucket.title),
                String.valueOf(f.bucket.publicationDate),
                String.valueOf(f.bucket.withIdentifier),
                String.valueOf(f.bucket.withoutIdentifier),
                csvEscape(String.join(f.bucket.sampleIds, ' ')),
                f.action == null ? '' : f.action,
                String.join(f.existingIds, ' ')
            }, ','));
        }
        return String.join(lines, '\n');
    }

    /** Quotes the value and defuses spreadsheet formulas: a leading = + - @ tab or CR gets a leading apostrophe. */
    @TestVisible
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

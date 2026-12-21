@IsTest
private class PubMigDuplicateReportTest {

    private static final Date D1 = Date.newInstance(2019, 7, 7);
    private static final Date D2 = Date.newInstance(2020, 1, 1);
    private static final Date D3 = Date.newInstance(2021, 8, 1);
    private static final Date D4 = Date.newInstance(2022, 2, 2);

    private static Publication pub(String title, Date d, String doi, String externalId) {
        return new Publication(Name = title, Title = title, PublishedDate = d, DigitalObjectIdentifier = doi, ExternalIdentifier = externalId);
    }

    private static PubMigDuplicateReport runInline(Integer chunkSize) {
        PubMigDuplicateReport r = new PubMigDuplicateReport();
        Database.QueryLocatorIterator it = r.start(null).iterator();
        List<Publication> chunk = new List<Publication>();
        while (it.hasNext()) {
            chunk.add((Publication) it.next());
            if (chunk.size() == chunkSize) {
                r.execute(null, chunk);
                chunk = new List<Publication>();
            }
        }
        if (!chunk.isEmpty()) {
            r.execute(null, chunk);
        }
        r.finish(null);
        return r;
    }

    @IsTest
    static void listsDuplicatesWhoeverCreatedThem() {
        List<Publication> pubs = new List<Publication>{
            pub('Abc Paper', D1, '10.5555/abc', null),                     // 0 ┐ DUPLICATE_DOI (spelling, case, other date)
            pub('ABC paper (copy)', D3, 'https://doi.org/10.5555/ABC', null), // 1 ┘
            pub('Registry Analysis', D2, null, '39990002'),                // 2 ┐ DUPLICATE_EXTERNAL_ID, whatever the switch
            pub('Registry Analysis', D2, null, '39990002'),                // 3 ┘   (and not also POSSIBLE_DUPLICATE: D12)
            pub('Urban Heat Islands', D1, null, null),                     // 4 ┐ POSSIBLE_DUPLICATE (no identifiers)
            pub('urban heat islands.', D1, null, null),                    // 5 ┘
            pub('Erratum', D2, '10.5555/e1', null),                        // 6 ┐ different DOIs: different papers, not listed
            pub('Erratum', D2, '10.5555/e2', null),                        // 7 ┘
            pub('Mixed', D4, '10.5555/m', null),                           // 8 ┐ POSSIBLE_DUPLICATE: one has no identifier
            pub('Mixed', D4, null, null),                                  // 9 ┘
            pub('Alone', D4, '10.5555/alone', null)                        // 10   nothing
        };
        insert pubs;
        Integer before = [SELECT COUNT() FROM Publication];

        Test.startTest();
        PubMigDuplicateReport r = runInline(3); // groups span chunks
        Test.stopTest();

        Map<String, List<PubMigDuplicateReport.Finding>> byCode = new Map<String, List<PubMigDuplicateReport.Finding>>();
        for (PubMigDuplicateReport.Finding f : r.findings) {
            if (!byCode.containsKey(f.code)) {
                byCode.put(f.code, new List<PubMigDuplicateReport.Finding>());
            }
            byCode.get(f.code).add(f);
        }
        Assert.areEqual(11, r.publicationsRead);
        Assert.areEqual(4, r.findingsTotal, String.valueOf(byCode));

        PubMigDuplicateReport.Finding doi = byCode.get(PubMigDuplicateReport.DUPLICATE_DOI)[0];
        Assert.areEqual(1, byCode.get(PubMigDuplicateReport.DUPLICATE_DOI).size(), 'listed once although it spans chunks');
        Assert.areEqual(new Set<Id>{ pubs[0].Id, pubs[1].Id }, new Set<Id>(doi.publicationIds));

        PubMigDuplicateReport.Finding ext = byCode.get(PubMigDuplicateReport.DUPLICATE_EXTERNAL_ID)[0];
        Assert.areEqual(new Set<Id>{ pubs[2].Id, pubs[3].Id }, new Set<Id>(ext.publicationIds));
        Assert.areEqual('39990002', ext.identifier);

        List<PubMigDuplicateReport.Finding> possible = byCode.get(PubMigDuplicateReport.POSSIBLE_DUPLICATE);
        Assert.areEqual(2, possible.size());
        Set<String> groups = new Set<String>();
        for (PubMigDuplicateReport.Finding f : possible) {
            groups.add(idKey(f.publicationIds));
        }
        Assert.isTrue(groups.contains(idKey(new List<Id>{ pubs[4].Id, pubs[5].Id })), String.valueOf(groups));
        Assert.isTrue(groups.contains(idKey(new List<Id>{ pubs[8].Id, pubs[9].Id })), String.valueOf(groups));

        String csv = r.toCsv();
        Assert.isTrue(csv.startsWith('Code,Identifier,Title,PublishedDate,Publications,WithoutIdentifier,PublicationIds'));
        Assert.areEqual(5, csv.split('\n').size(), 'header + 4 groups');
        Assert.areEqual(before, [SELECT COUNT() FROM Publication], 'read-only');
    }

    private static String idKey(List<Id> ids) {
        List<String> sorted = new List<String>();
        for (Id i : ids) {
            sorted.add(String.valueOf(i));
        }
        sorted.sort();
        return String.join(sorted, ' ');
    }

    @IsTest
    static void externalIdDuplicatesListedWithSwitchOff() {
        PubMigConfig.matchByExternalIdOverride = false;
        insert new List<Publication>{ pub('A', D1, null, 'PMID-1'), pub('B', D2, null, 'PMID-1') };

        PubMigDuplicateReport r = runInline(200);

        Assert.areEqual(1, r.findingsTotal);
        Assert.areEqual(PubMigDuplicateReport.DUPLICATE_EXTERNAL_ID, r.findings[0].code);
    }

    // W-25044192: the email can be dropped after sendEmail succeeds, so the CSV is always saved as a File too
    @IsTest
    static void savesCsvAsFileForRunningUser() {
        insert new List<Publication>{ pub('A', D1, '10.5555/x', null), pub('B', D1, '10.5555/X', null) };

        PubMigDuplicateReport r = runInline(200);

        List<ContentVersion> files = [SELECT Id, Title, VersionData, OwnerId FROM ContentVersion
                                      WHERE PathOnClient = :PubMigDuplicateReport.CSV_FILE_NAME];
        Assert.areEqual(1, files.size(), 'one File per report');
        Assert.areEqual(r.toCsv(), files[0].VersionData.toString());
        Assert.areEqual(UserInfo.getUserId(), files[0].OwnerId);
        Assert.isTrue(files[0].Title.startsWith('Publication duplicate report '), files[0].Title);
        Assert.areEqual(files[0].Id, r.file.contentVersionId);
        Assert.isTrue(r.summary.contains(String.valueOf(files[0].Id)), 'the email says where the File is: ' + r.summary);
    }

    @IsTest
    static void fileProblemDoesNotStopTheReport() {
        insert new List<Publication>{ pub('A', D1, '10.5555/x', null), pub('B', D1, '10.5555/X', null) };
        PubMigReportFile.failForTest = true;

        PubMigDuplicateReport r = runInline(200);

        Assert.areEqual(0, [SELECT COUNT() FROM ContentVersion WHERE PathOnClient = :PubMigDuplicateReport.CSV_FILE_NAME]);
        Assert.isNull(r.file.contentVersionId);
        Assert.isTrue(r.summary.contains('could not be saved as a File'), r.summary);
        Assert.areEqual(1, r.findingsTotal, 'the report itself is unaffected');
    }

    @IsTest
    static void realBatchRuns() {
        insert new List<Publication>{ pub('A', D1, '10.5555/x', null), pub('B', D1, '10.5555/X', null) };

        Test.startTest();
        Id jobId = PubMigDuplicateReport.run();
        Test.stopTest();

        Assert.areEqual('Completed', [SELECT Status FROM AsyncApexJob WHERE Id = :jobId].Status);
    }
}

/**
 * Linking to Publications the migration didn't create (W-25044192): matching by DOI / External Identifier,
 * filling in blank fields, contributor reuse, compensation, the pre-flight findings (Path A).
 * The matching switches are set per test through PubMigConfig's @TestVisible overrides.
 */
@IsTest
private class PubMigExistingMatchTest {

    private static final Date D1 = Date.newInstance(2023, 5, 10);
    private static final String DOI = '10.5555/pubmig.test.abc';
    private static final String ROLE_1 = 'PrimaryAuthor';
    private static final String ROLE_2 = 'SecondaryAuthor';

    @TestSetup
    static void parties() {
        PubMigTestData.account();
        if (PubMigTestData.contributorAccepts('Individual')) {
            PubMigTestData.individual();
        } else {
            insert new Account(Name = 'PubMig Stand-in Individual');
        }
        if (PubMigTestData.contributorAccepts('HealthcareProvider')) {
            PubMigTestData.healthcareProvider();
        } else {
            insert new Account(Name = 'PubMig Stand-in Provider');
        }
    }

    private static Id acct() {
        return [SELECT Id FROM Account WHERE Name = 'PubMig Test University' LIMIT 1].Id;
    }

    private static Id indiv() {
        if (!PubMigTestData.contributorAccepts('Individual')) {
            return [SELECT Id FROM Account WHERE Name = 'PubMig Stand-in Individual' LIMIT 1].Id;
        }
        return [SELECT Id FROM Individual WHERE LastName = 'PubMigIndividual' LIMIT 1].Id;
    }

    private static Id hcp() {
        if (!PubMigTestData.contributorAccepts('HealthcareProvider')) {
            return [SELECT Id FROM Account WHERE Name = 'PubMig Stand-in Provider' LIMIT 1].Id;
        }
        return [SELECT Id FROM HealthcareProvider WHERE Name = 'PubMig Test Provider' LIMIT 1].Id;
    }

    /** A Publication made by hand (not by the migration). */
    private static Publication handMade(String title, Date d, String doi, String externalId) {
        Publication p = new Publication(Name = title, Title = title, PublishedDate = d, OriginalSourceName = 'Nature',
            DigitalObjectIdentifier = doi, ExternalIdentifier = externalId);
        insert p;
        return p;
    }

    private static Publication reload(Id pubId) {
        return [SELECT Id, AbstractText, PublicationUrl, CitationCount, OriginalSourceName, DigitalObjectIdentifier
                FROM Publication WHERE Id = :pubId];
    }

    private static String msg(Id rowId) {
        return PubMigTestData.message(PubMigTestData.state().get(rowId));
    }

    // 1: hand-made Publication with a bare DOI; rows use https://doi.org/ and doi: forms, upper case
    //    → linked, 0 new Publications, blanks filled from the first row, other values never changed
    @IsTest
    static void doiMatchLinksAndFillsBlanks() {
        Publication p = handMade('Protein Folding Atlas', D1, DOI, null);
        PartyPublication r1 = PubMigTestData.row(acct(), 'Protein Folding Atlas', D1, 'https://doi.org/' + DOI.toUpperCase());
        r1.Summary = 'Abstract from R1';
        r1.Url = 'https://example.org/r1';
        r1.CitationCount = 42;
        PartyPublication r2 = PubMigTestData.row(indiv(), 'Protein Folding Atlas', D1, 'doi:' + DOI);
        r2.PublishedOn = 'Science'; // P says Nature
        PubMigTestData.insertRows(new List<PartyPublication>{ r1, r2 });

        PubMigSummary s = PubMigTestData.runMigration();

        Assert.areEqual(1, PubMigTestData.publicationCount(), 'no new Publication');
        Assert.areEqual(2, PubMigTestData.contributorCount());
        Assert.areEqual(0, s.publicationsCreated);
        Assert.areEqual(1, s.publicationsLinkedExisting);
        Assert.areEqual(2, s.migrated);
        Map<Id, SObject> st = PubMigTestData.state();
        Assert.areEqual(p.Id, PubMigTestData.publicationId(st.get(r1.Id)));
        Assert.areEqual(p.Id, PubMigTestData.publicationId(st.get(r2.Id)));

        String m1 = PubMigTestData.message(st.get(r1.Id));
        Assert.isTrue(m1.startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), m1);
        Assert.isTrue(m1.contains(PubMigEngine.PUBLICATION_FIELDS_FILLED), m1);
        Assert.isFalse(m1.contains(PubMigEngine.PAPER_FIELD_CONFLICT), 'DOI case/prefix and filled fields are not conflicts: ' + m1);
        String m2 = PubMigTestData.message(st.get(r2.Id));
        Assert.isTrue(m2.startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), m2);
        Assert.isFalse(m2.contains(PubMigEngine.PUBLICATION_FIELDS_FILLED), m2);
        Assert.isTrue(m2.contains(PubMigEngine.PAPER_FIELD_CONFLICT) && m2.contains('OriginalSourceName'), m2);
        Assert.isFalse(m2.contains('AbstractText'), 'R2 has no abstract: a blank is not a conflict: ' + m2);

        Publication after = reload(p.Id);
        Assert.areEqual('Abstract from R1', after.AbstractText);
        Assert.areEqual('https://example.org/r1', after.PublicationUrl);
        Assert.areEqual(42, after.CitationCount);
        Assert.areEqual('Nature', after.OriginalSourceName, 'non-blank value never changed');
        Assert.areEqual(DOI, after.DigitalObjectIdentifier);
        Assert.areEqual(2, s.warningsByCode.get(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION));
        Assert.areEqual(1, s.warningsByCode.get(PubMigEngine.PUBLICATION_FIELDS_FILLED));
        Assert.isTrue(s.render(null).contains('Papers linked to existing Publications: 1'));
    }

    // 2 (D5): the person is already a Contributor of the hand-made Publication in another role → reused
    @IsTest
    static void existingContributorReusedInAnyRole() {
        Publication p = handMade('Paper', D1, DOI, null);
        PublicationContributor existing = new PublicationContributor(PublicationId = p.Id, ContributorId = acct(),
            ContributorRole = ROLE_1, IsEqualContribution = false);
        insert existing;
        PartyPublication r = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r.PartyRoleType = ROLE_2;
        PubMigTestData.insertRows(new List<PartyPublication>{ r });

        PubMigSummary s = PubMigTestData.runMigration();

        Assert.areEqual(1, PubMigTestData.contributorCount(), 'no second Contributor');
        Assert.areEqual(existing.Id, PubMigTestData.contributorId(PubMigTestData.state().get(r.Id)));
        Assert.areEqual(1, s.contributorsReused);
        Assert.areEqual(ROLE_1, [SELECT ContributorRole FROM PublicationContributor].ContributorRole, 'existing Contributor not changed');
        Assert.isFalse(msg(r.Id).contains('Role'), 'no role warning (D9 does not exist)');
    }

    // 3 (D3): two hand-made Publications with the same DOI → the paper fails, nothing created
    @IsTest
    static void twoMatchesFailAmbiguousAndCreateNothing() {
        Publication a = handMade('Dup', D1, DOI, null);
        Publication b = handMade('Dup', D1, 'https://doi.org/' + DOI.toUpperCase(), null);
        List<PartyPublication> rows = PubMigTestData.insertRows(new List<PartyPublication>{
            PubMigTestData.row(acct(), 'Dup', D1, DOI),
            PubMigTestData.row(indiv(), 'Dup', D1, DOI)
        });

        PubMigSummary s = PubMigTestData.runMigration();

        Assert.areEqual(2, PubMigTestData.publicationCount());
        Assert.areEqual(0, PubMigTestData.contributorCount());
        Assert.areEqual(2, s.failedByCode.get(PubMigEngine.AMBIGUOUS_EXISTING_PUBLICATION));
        Map<Id, SObject> st = PubMigTestData.state();
        for (PartyPublication r : rows) {
            Assert.areEqual(PubMigOutcome.STATUS_FAILED, PubMigTestData.status(st.get(r.Id)));
            Assert.areEqual(PubMigEngine.AMBIGUOUS_EXISTING_PUBLICATION, PubMigTestData.code(st.get(r.Id)));
            String m = PubMigTestData.message(st.get(r.Id));
            Assert.isTrue(m.contains(a.Id) && m.contains(b.Id), m);
        }
    }

    // 4 (AC 5): matching switched off → today's behavior: a new Publication, no warning
    @IsTest
    static void switchOffCreatesNewPublication() {
        PubMigConfig.matchByDoiOverride = false;
        PubMigConfig.matchByExternalIdOverride = false;
        handMade('Paper', D1, DOI, null);
        PartyPublication r = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        PubMigTestData.insertRows(new List<PartyPublication>{ r });

        PubMigSummary s = PubMigTestData.runMigration();

        Assert.areEqual(2, PubMigTestData.publicationCount());
        Assert.areEqual(1, s.publicationsCreated);
        Assert.areEqual(0, s.publicationsLinkedExisting);
        Assert.isNull(msg(r.Id));
    }

    // 5: External Identifier (PMID) matching is opt-in
    @IsTest
    static void externalIdOffByDefaultCreatesNew() {
        handMade('Trial Readout', D1, null, '39990001');
        PartyPublication r = PubMigTestData.row(acct(), 'Trial Readout', D1, '39990001');
        PubMigTestData.insertRows(new List<PartyPublication>{ r });

        PubMigTestData.runMigration();

        Assert.areEqual(2, PubMigTestData.publicationCount(), 'MATCH_EXISTING_BY_EXTERNAL_ID is off by default');
    }

    @IsTest
    static void externalIdOnLinks() {
        PubMigConfig.matchByExternalIdOverride = true;
        Publication p = handMade('Trial Readout', D1, null, '39990001');
        PartyPublication r = PubMigTestData.row(acct(), 'Trial Readout', D1, ' 39990001 ');
        PubMigTestData.insertRows(new List<PartyPublication>{ r });

        PubMigTestData.runMigration();

        Assert.areEqual(1, PubMigTestData.publicationCount());
        Assert.areEqual(p.Id, PubMigTestData.publicationId(PubMigTestData.state().get(r.Id)));
        Assert.isTrue(msg(r.Id).startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION));
    }

    // 6 (D10, D10a): status write blocked → the added Contributor is removed, the hand-made Publication and the
    //    filled-in fields stay, the summary lists the fill; the rerun links with no new fill
    @IsTest
    static void statusWriteBlockedKeepsHandMadePublicationAndFills() {
        Publication p = handMade('Paper', D1, DOI, null);
        PartyPublication r = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r.Summary = 'Filled abstract';
        PubMigTestData.insertRows(new List<PartyPublication>{ r });

        PubMigSummary s = PubMigTestData.runMigration(new FailingRecordTracker(new Set<Id>{ r.Id }), 200);

        Assert.isNull(PubMigTestData.status(PubMigTestData.state().get(r.Id)));
        Assert.areEqual(1, PubMigTestData.publicationCount(), 'hand-made Publication still exists');
        Assert.areEqual(0, PubMigTestData.contributorCount(), 'added Contributor compensated');
        Assert.areEqual(1, s.contributorsCompensated);
        Assert.areEqual(0, s.publicationsCompensated);
        Assert.areEqual('Filled abstract', reload(p.Id).AbstractText, 'fill stays (D10)');
        Assert.areEqual(1, s.fillsNotRecordedTotal);
        Assert.isTrue(s.fillsNotRecorded[0].contains(p.Id) && s.fillsNotRecorded[0].contains('AbstractText'));
        Assert.isTrue(s.render(null).contains('Blank fields were filled in'));
        Assert.areEqual(0, s.publicationsLinkedExisting, 'nothing recorded as linked');

        PubMigSummary again = PubMigTestData.runMigration();

        Map<Id, SObject> st = PubMigTestData.state();
        Assert.areEqual(PubMigOutcome.STATUS_MIGRATED, PubMigTestData.status(st.get(r.Id)));
        Assert.areEqual(p.Id, PubMigTestData.publicationId(st.get(r.Id)));
        Assert.isFalse(PubMigTestData.message(st.get(r.Id)).contains(PubMigEngine.PUBLICATION_FIELDS_FILLED), 'nothing new to fill');
        Assert.areEqual(1, PubMigTestData.contributorCount());
        Assert.areEqual(1, PubMigTestData.publicationCount());
        Assert.areEqual(0, again.fillsNotRecordedTotal);
    }

    // 7: group split across chunks → later chunks link to the hand-made Publication too (through the tracker)
    //    and keep the linked rules: blanks and DOI spelling aren't conflicts, blanks are filled in (D4), the
    //    person's Contributor is reused in any role (D5)
    @IsTest
    static void splitGroupLinksInEveryChunk() {
        Publication p = handMade('Paper', D1, DOI, null);
        PartyPublication r1 = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r1.PartyRoleType = ROLE_1;
        PartyPublication r2 = PubMigTestData.row(indiv(), 'Paper', D1, 'https://doi.org/' + DOI.toUpperCase());
        r2.PublishedOn = null; // blank on the row: not a conflict
        PartyPublication r3 = PubMigTestData.row(hcp(), 'Paper', D1, 'doi:' + DOI);
        r3.Url = 'https://example.org/r3'; // blank on P: filled in from this chunk
        PartyPublication r4 = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r4.PartyRoleType = ROLE_2; // same person as r1, other role
        List<PartyPublication> rows = PubMigTestData.insertRows(new List<PartyPublication>{ r1, r2, r3, r4 });

        PubMigSummary s = PubMigTestData.runMigration(null, 1);

        Assert.areEqual(1, PubMigTestData.publicationCount());
        Assert.areEqual(3, PubMigTestData.contributorCount(), 'r4 reuses r1\'s Contributor (D5)');
        Map<Id, SObject> st = PubMigTestData.state();
        for (PartyPublication r : rows) {
            Assert.areEqual(PubMigOutcome.STATUS_MIGRATED, PubMigTestData.status(st.get(r.Id)));
            Assert.areEqual(p.Id, PubMigTestData.publicationId(st.get(r.Id)));
            String m = PubMigTestData.message(st.get(r.Id));
            Assert.isTrue(m != null && m.startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), r.Id + ': ' + m);
            Assert.isFalse(m.contains(PubMigEngine.PAPER_FIELD_CONFLICT), r.Id + ': ' + m);
        }
        Assert.areEqual(PubMigTestData.contributorId(st.get(r1.Id)), PubMigTestData.contributorId(st.get(r4.Id)));
        Assert.isTrue(msg(r3.Id).contains(PubMigEngine.PUBLICATION_FIELDS_FILLED), msg(r3.Id));
        Assert.areEqual('https://example.org/r3', reload(p.Id).PublicationUrl);
        Assert.areEqual(1, s.publicationsLinkedExisting, 'one paper, counted once');
        Assert.areEqual(4, s.warningsByCode.get(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION));
    }

    // 7b: new rows for a paper an earlier run linked (or a Failed row retried) → the same linked rules
    @IsTest
    static void laterRunRowsForLinkedPublicationStayLinked() {
        Publication p = handMade('Paper', D1, DOI, null);
        PartyPublication r1 = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r1.PartyRoleType = ROLE_1;
        PubMigTestData.insertRows(new List<PartyPublication>{ r1 });
        PubMigTestData.runMigration();

        PartyPublication r2 = PubMigTestData.row(acct(), 'Paper', D1, 'https://doi.org/' + DOI.toUpperCase());
        r2.PartyRoleType = ROLE_2;
        r2.PublishedOn = null;
        r2.Url = 'https://example.org/late';
        PartyPublication r3 = PubMigTestData.row(indiv(), 'Paper', D1, DOI);
        r3.PublishedOn = 'Science'; // P says Nature
        PubMigTestData.insertRows(new List<PartyPublication>{ r2, r3 });

        PubMigSummary s = PubMigTestData.runMigration();

        Assert.areEqual(1, PubMigTestData.publicationCount());
        Assert.areEqual(0, s.publicationsCreated);
        Assert.areEqual(2, PubMigTestData.contributorCount(), 'r2 reuses r1\'s Contributor (D5)');
        Map<Id, SObject> st = PubMigTestData.state();
        Assert.areEqual(PubMigTestData.contributorId(st.get(r1.Id)), PubMigTestData.contributorId(st.get(r2.Id)));

        String m2 = msg(r2.Id);
        Assert.isTrue(m2.startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), m2);
        Assert.isTrue(m2.contains(PubMigEngine.PUBLICATION_FIELDS_FILLED), m2);
        Assert.isFalse(m2.contains(PubMigEngine.PAPER_FIELD_CONFLICT), 'blank source and DOI spelling are not conflicts: ' + m2);
        String m3 = msg(r3.Id);
        Assert.isTrue(m3.startsWith(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), m3);
        String conflict = lineOf(m3, PubMigEngine.PAPER_FIELD_CONFLICT);
        Assert.isTrue(conflict.contains('OriginalSourceName') && conflict.contains('already existed'), m3);
        Assert.isFalse(conflict.contains('PublicationUrl'), 'compared with the filled-in value: ' + m3);

        Assert.areEqual('https://example.org/late', reload(p.Id).PublicationUrl);
        Assert.areEqual('Nature', reload(p.Id).OriginalSourceName);
        Assert.areEqual(2, s.warningsByCode.get(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION));
        Assert.areEqual(0, s.publicationsLinkedExisting, 'the paper was linked by the earlier run');
    }

    // 7c (AC 5): matching switched off after a paper was linked → new rows get today's behavior (no link rules, no fill)
    @IsTest
    static void switchOffAfterLinkingKeepsTodaysBehavior() {
        Publication p = handMade('Paper', D1, DOI, null);
        PubMigTestData.insertRows(new List<PartyPublication>{ PubMigTestData.row(acct(), 'Paper', D1, DOI) });
        PubMigTestData.runMigration();
        PubMigConfig.matchByDoiOverride = false;
        PubMigConfig.matchByExternalIdOverride = false;
        PartyPublication r2 = PubMigTestData.row(indiv(), 'Paper', D1, DOI);
        r2.Url = 'https://example.org/late';
        PubMigTestData.insertRows(new List<PartyPublication>{ r2 });

        PubMigTestData.runMigration();

        Assert.areEqual(1, PubMigTestData.publicationCount(), 'the tracker still knows the paper');
        Assert.areEqual(p.Id, PubMigTestData.publicationId(PubMigTestData.state().get(r2.Id)));
        String m2 = msg(r2.Id);
        Assert.isTrue(m2 == null || !m2.contains(PubMigEngine.LINKED_TO_EXISTING_PUBLICATION), m2);
        Assert.isNull(reload(p.Id).PublicationUrl, 'no fill with matching off');
    }

    // 8 (D4, D10b): differing non-blank values → PAPER_FIELD_CONFLICT, Publication values unchanged; later rows are
    //    compared with the filled-in values
    @IsTest
    static void differingValuesWarnAndNeverOverwrite() {
        Publication p = handMade('Paper', D1, DOI, null);
        p.AbstractText = 'Hand-made abstract';
        p.CitationCount = 5;
        update p;
        PartyPublication r1 = PubMigTestData.row(acct(), 'Paper', D1, DOI);
        r1.Summary = 'Different abstract';
        r1.CitationCount = 7;
        r1.Url = 'https://example.org/first';
        PartyPublication r2 = PubMigTestData.row(indiv(), 'Paper', D1, DOI);
        r2.Url = 'https://example.org/second';
        PubMigTestData.insertRows(new List<PartyPublication>{ r1, r2 });

        PubMigTestData.runMigration();

        Publication after = reload(p.Id);
        Assert.areEqual('Hand-made abstract', after.AbstractText);
        Assert.areEqual(5, after.CitationCount);
        Assert.areEqual('https://example.org/first', after.PublicationUrl, 'filled from the first row');
        String m1 = msg(r1.Id);
        Assert.isTrue(m1.contains(PubMigEngine.PAPER_FIELD_CONFLICT) && m1.contains('AbstractText') && m1.contains('CitationCount'), m1);
        Assert.isFalse(lineOf(m1, PubMigEngine.PAPER_FIELD_CONFLICT).contains('PublicationUrl'), 'a filled field is not a conflict: ' + m1);
        String m2 = msg(r2.Id);
        Assert.isTrue(m2.contains(PubMigEngine.PAPER_FIELD_CONFLICT) && m2.contains('PublicationUrl'), 'compared with the filled value: ' + m2);
    }

    // AC 8: 200 rows linking to 200 hand-made Publications in one chunk; no SOQL or DML in loops
    @IsTest
    static void bulk200LinkedRowsStayWithinLimits() {
        List<Publication> pubs = new List<Publication>();
        for (Integer i = 0; i < 200; i++) {
            pubs.add(new Publication(Name = 'Bulk ' + i, Title = 'Bulk ' + i, PublishedDate = D1, DigitalObjectIdentifier = '10.5555/bulk.' + i));
        }
        insert pubs;
        List<PartyPublication> rows = new List<PartyPublication>();
        Id a = acct();
        for (Integer i = 0; i < 200; i++) {
            PartyPublication r = PubMigTestData.row(a, 'Bulk ' + i, D1, 'https://doi.org/10.5555/BULK.' + i);
            r.Summary = 'Abstract ' + i;
            rows.add(r);
        }
        PubMigTestData.insertRows(rows);

        Test.startTest();
        PubMigSummary s = PubMigTestData.runMigration(null, 200);
        Integer queries = Limits.getQueries();
        Integer dml = Limits.getDmlStatements();
        Test.stopTest();

        Assert.areEqual(200, s.migrated);
        Assert.areEqual(200, s.publicationsLinkedExisting);
        Assert.areEqual(0, s.publicationsCreated);
        Assert.areEqual(200, PubMigTestData.publicationCount());
        Integer filled = 0;
        for (Publication p : [SELECT AbstractText FROM Publication]) {
            if (p.AbstractText != null && p.AbstractText.startsWith('Abstract ')) {
                filled++;
            }
        }
        Assert.areEqual(200, filled, 'all blank abstracts filled');
        Assert.isTrue(queries <= 20, 'SOQL for start + 1 chunk + finish: ' + queries);
        Assert.isTrue(dml <= 10, 'DML for 1 chunk: ' + dml);
        System.debug(LoggingLevel.WARN, 'BULK200 SOQL=' + queries + ' DML=' + dml);
    }

    // Engine: no identifier → never matched automatically (SD-D7)
    @IsTest
    static void noIdentifierNeverAutoMatched() {
        handMade('Coastal Erosion Survey', D1, null, null);
        PubMigTestData.insertRows(new List<PartyPublication>{ PubMigTestData.row(acct(), 'coastal erosion survey', D1, null) });

        PubMigTestData.runMigration();

        Assert.areEqual(2, PubMigTestData.publicationCount());
    }

    // Guard (D10c): with matching on, an admin passes the edit checks
    @IsTest
    static void guardPassesWithMatchingOn() {
        PubMigConfig.matchByDoiOverride = true;
        PubMigConfig.matchByExternalIdOverride = true;
        Assert.isTrue(PubMigGuard.targetProblems().isEmpty(), String.join(PubMigGuard.targetProblems(), '\n'));
    }

    // Guard (D10c): the edit checks don't repeat what the create checks already reported
    @IsTest
    static void guardReportsEachFieldOnce() {
        PubMigConfig.matchByDoiOverride = true;
        PubMigConfig.matchByExternalIdOverride = true;
        User u = new User(
            ProfileId = [SELECT Id FROM Profile WHERE Name = 'Minimum Access - Salesforce' LIMIT 1].Id,
            LastName = 'PubMigGuard', Alias = 'pmguard', Email = 'pubmig.guard@example.com',
            Username = 'pubmig.guard.' + System.currentTimeMillis() + '@example.com',
            EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US', LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles'
        );
        insert u;
        List<String> problems;
        System.runAs(u) {
            problems = PubMigGuard.targetProblems();
        }

        String all = String.join(problems, '\n');
        Assert.isTrue(all.contains('lacks create/delete on Publication ('), 'no Publication access at all: ' + all);
        Assert.isFalse(all.contains('lacks edit on Publication,'), 'already covered by the create/delete line: ' + all);
        Map<String, Integer> linesByField = new Map<String, Integer>();
        for (String line : problems) {
            Matcher m = Pattern.compile('\\bPublication\\.(\\w+)').matcher(line);
            while (m.find()) {
                String f = m.group(1);
                linesByField.put(f, linesByField.containsKey(f) ? linesByField.get(f) + 1 : 1);
            }
        }
        Assert.isTrue(linesByField.containsKey('AbstractText'), all);
        for (String f : linesByField.keySet()) {
            Assert.areEqual(1, linesByField.get(f), 'Publication.' + f + ' reported more than once:\n' + all);
        }
    }

    // 9 (D7): pre-flight lists will link / will duplicate / ambiguous / possible; creates nothing
    @IsTest
    static void preflightListsExistingPublications() {
        Publication p1 = handMade('Linked Paper', D1, DOI, null);
        Publication p2a = handMade('Dup Paper', D1, '10.5555/dup', null);
        Publication p2b = handMade('Dup Paper', D1, 'doi:10.5555/DUP', null);
        Publication p3 = handMade('Pmid Paper', D1, null, '39990001');
        Publication p5 = handMade('Coastal Erosion Survey', D1, null, null);
        Id a = acct();
        List<PartyPublication> rows = PubMigTestData.insertRows(new List<PartyPublication>{
            PubMigTestData.row(a, 'Linked Paper', D1, 'https://doi.org/' + DOI),
            PubMigTestData.row(a, 'Dup Paper', D1, '10.5555/dup'),
            PubMigTestData.row(a, 'Pmid Paper', D1, '39990001'),
            PubMigTestData.row(a, 'coastal erosion survey', D1, null),
            PubMigTestData.row(a, 'New Paper', D1, '10.5555/new')
        });
        Integer pubsBefore = PubMigTestData.publicationCount();

        PubMigPreflightBatch b = new PubMigPreflightBatch();
        Database.QueryLocatorIterator it = b.start(null).iterator();
        List<PartyPublication> scope = new List<PartyPublication>();
        while (it.hasNext()) {
            scope.add((PartyPublication) it.next());
        }
        b.execute(null, new List<PartyPublication>{ scope[0], scope[1] });
        b.execute(null, new List<PartyPublication>{ scope[2], scope[3], scope[4] });
        b.finish(null);

        Map<String, PubMigPreflightBatch.Finding> byTitle = new Map<String, PubMigPreflightBatch.Finding>();
        for (PubMigPreflightBatch.Finding f : b.findings) {
            byTitle.put(PubMigRules.norm(f.bucket.title), f);
        }
        Assert.areEqual(4, b.findingsTotal, String.valueOf(byTitle.keySet()));
        assertFinding(byTitle.get('linked paper'), PubMigPreflightBatch.EXISTING_PUBLICATION, PubMigPreflightBatch.WILL_LINK, new List<Id>{ p1.Id });
        assertFinding(byTitle.get('dup paper'), PubMigPreflightBatch.AMBIGUOUS_EXISTING, PubMigPreflightBatch.WILL_FAIL, new List<Id>{ p2a.Id, p2b.Id });
        assertFinding(byTitle.get('pmid paper'), PubMigPreflightBatch.EXISTING_PUBLICATION, PubMigPreflightBatch.WILL_DUPLICATE, new List<Id>{ p3.Id });
        assertFinding(byTitle.get('coastal erosion survey'), PubMigPreflightBatch.POSSIBLE_EXISTING, PubMigPreflightBatch.REVIEW, new List<Id>{ p5.Id });
        Assert.isFalse(byTitle.containsKey('new paper'));

        String csv = b.toCsv();
        Assert.isTrue(csv.startsWith('Code,Title,PublicationDate,RowsWithIdentifier,RowsWithoutIdentifier,RecordIds,Action,ExistingPublicationIds'));
        Assert.areEqual(5, csv.split('\n').size(), 'header + 4 findings');
        Assert.areEqual(pubsBefore, PubMigTestData.publicationCount(), 'pre-flight is read-only');
    }

    // Pre-flight: a paper the migration already linked or created isn't reported as "existing"
    @IsTest
    static void preflightSkipsPapersTheMigrationAlreadyHandled() {
        handMade('Linked Paper', D1, DOI, null);
        PubMigTestData.insertRows(new List<PartyPublication>{ PubMigTestData.row(acct(), 'Linked Paper', D1, DOI) });
        PubMigTestData.runMigration();
        // a new author row for the same paper, still to migrate
        PubMigTestData.insertRows(new List<PartyPublication>{ PubMigTestData.row(indiv(), 'Linked Paper', D1, DOI) });

        PubMigPreflightBatch b = new PubMigPreflightBatch();
        Database.QueryLocatorIterator it = b.start(null).iterator();
        List<PartyPublication> scope = new List<PartyPublication>();
        while (it.hasNext()) {
            scope.add((PartyPublication) it.next());
        }
        b.execute(null, scope);
        b.finish(null);

        Assert.areEqual(0, b.findingsTotal, 'the tracker already resolves this paper');
    }

    private static String lineOf(String message, String code) {
        for (String line : message.split('\n')) {
            if (line.startsWith(code)) {
                return line;
            }
        }
        return '';
    }

    private static void assertFinding(PubMigPreflightBatch.Finding f, String code, String action, List<Id> ids) {
        Assert.isNotNull(f, code);
        Assert.areEqual(code, f.code);
        Assert.areEqual(action, f.action);
        Assert.areEqual(new Set<Id>(ids), new Set<Id>(f.existingIds));
    }

    /** Simulates a validation rule on PartyPublication that blocks the status write for some rows. */
    private class FailingRecordTracker implements PubMigTracker {
        private final PartyPublicationFieldTracker delegate = new PartyPublicationFieldTracker();
        private final Set<Id> failIds;

        public FailingRecordTracker(Set<Id> failIds) {
            this.failIds = failIds;
        }
        public List<String> checkPrerequisites() {
            return delegate.checkPrerequisites();
        }
        public Database.QueryLocator candidates() {
            return delegate.candidates();
        }
        public Map<Id, PubMigOutcome> eligible(Set<Id> sourceIds) {
            return delegate.eligible(sourceIds);
        }
        public Map<String, Id> existingPublicationByGroupKey(Set<String> groupKeys) {
            return delegate.existingPublicationByGroupKey(groupKeys);
        }
        public Map<Id, String> record(List<PubMigOutcome> outcomes) {
            List<PubMigOutcome> pass = new List<PubMigOutcome>();
            Map<Id, String> failed = new Map<Id, String>();
            for (PubMigOutcome o : outcomes) {
                if (failIds.contains(o.sourceId)) {
                    failed.put(o.sourceId, 'FIELD_CUSTOM_VALIDATION_EXCEPTION: blocked by test');
                } else {
                    pass.add(o);
                }
            }
            failed.putAll(delegate.record(pass));
            return failed;
        }
    }
}

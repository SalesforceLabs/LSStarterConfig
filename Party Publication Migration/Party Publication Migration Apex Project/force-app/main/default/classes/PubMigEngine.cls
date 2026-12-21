/**
 * Processes one chunk of PartyPublication rows (design §3.1, §6.3).
 *
 *   SOQL  1  tracker.eligible                     current state of still-eligible rows
 *   SOQL  2  source rows                          standard fields only
 *   SOQL  3  tracker.existingPublicationByGroupKey Publications earlier runs/chunks created or linked to; a
 *                                                 tracker that is a PubMigLinkReader also says which were
 *                                                 linked, so later rows of those papers keep the linked rules
 *   SOQL 3b  PubMigExistingMatch.find             other Publications with the same DOI / External Identifier;
 *                                                 only when a matching switch is on (PubMigConfig)
 *   SOQL  4  inactive owners                      only when the chunk creates Publications
 *   SOQL  5  existing Publications                for PAPER_FIELD_CONFLICT and filling in blank fields
 *   SOQL  6  existing Contributors                reuse (PublicationId, ContributorId, Role); on a linked
 *                                                 Publication, (PublicationId, ContributorId) in any role
 *   DML   1  insert Publications                  allOrNone=false
 *   DML  2b  update linked Publications           blank fields only, allOrNone=false
 *   DML   2  insert Contributors                  allOrNone=false
 *   DML   3  tracker.record                       migration fields only
 *   DML 4-5  compensation deletes                 only records created in THIS transaction
 *
 * No SOQL or DML inside loops. Never deletes customer data. On an existing Publication, only fills in
 * blank fields and never overwrites a non-blank value; never updates an existing Contributor (I6).
 * Filled-in fields are kept if the row's status write fails; compensation deletes only records
 * created in this transaction.
 */
public without sharing class PubMigEngine {

    // Error codes (design §5)
    public static final String MISSING_PUBLICATION_DATE = 'MISSING_PUBLICATION_DATE';
    public static final String PUBLICATION_CREATE_FAILED = 'PUBLICATION_CREATE_FAILED';
    public static final String CONTRIBUTOR_CREATE_FAILED = 'CONTRIBUTOR_CREATE_FAILED';
    public static final String CUSTOM_FIELD_WRITE_FAILED = 'CUSTOM_FIELD_WRITE_FAILED';
    public static final String AMBIGUOUS_EXISTING_PUBLICATION = 'AMBIGUOUS_EXISTING_PUBLICATION';
    // Warning codes
    public static final String PAPER_FIELD_CONFLICT = 'PAPER_FIELD_CONFLICT';
    public static final String OWNER_INACTIVE_REASSIGNED = 'OWNER_INACTIVE_REASSIGNED';
    public static final String LINKED_TO_EXISTING_PUBLICATION = 'LINKED_TO_EXISTING_PUBLICATION';
    public static final String PUBLICATION_FIELDS_FILLED = 'PUBLICATION_FIELDS_FILLED';

    @TestVisible
    private static final String MSG_MISSING_DATE =
        'Publication Date is required. Each PartyPublication record must have its own Publication Date; ' +
        'the migration doesn\'t copy it from other records of the same publication. ' +
        'Populate Publication Date, then rerun the migration.';

    public class ChunkResult {
        public List<PubMigOutcome> outcomes = new List<PubMigOutcome>();
        public Map<Id, String> notRecorded = new Map<Id, String>();
        public List<String> compensationFailures = new List<String>();
        public Integer publicationsCreated = 0;
        public Integer contributorsCreated = 0;
        public Integer contributorsReused = 0;
        public Integer publicationsCompensated = 0;
        public Integer contributorsCompensated = 0;
        /** Publications the migration didn't create that this chunk linked papers to (D2) */
        public Integer publicationsLinkedExisting = 0;
        /** Blank fields filled in on a linked Publication whose source record doesn't show it as Migrated (D10a) */
        public List<String> fillsNotRecorded = new List<String>();
    }

    /** Blank fields filled in on a linked Publication from one source row (D4, D10b). */
    private class Fill {
        final Id publicationId;
        final Id sourceId;
        final List<String> fields;
        Fill(Id publicationId, Id sourceId, List<String> fields) {
            this.publicationId = publicationId;
            this.sourceId = sourceId;
            this.fields = fields;
        }
    }

    private final PubMigTracker tracker;
    private final PubMigInsertHook hook; // null in production runs

    public PubMigEngine(PubMigTracker tracker) {
        this(tracker, null);
    }

    public PubMigEngine(PubMigTracker tracker, PubMigInsertHook hook) {
        this.tracker = tracker;
        this.hook = hook;
    }

    public ChunkResult run(Set<Id> scopeIds) {
        ChunkResult res = new ChunkResult();

        // ------------------------------------------------ re-check eligibility at execute time (§6.1)
        Map<Id, PubMigOutcome> previous = tracker.eligible(scopeIds);
        if (previous.isEmpty()) {
            return res;
        }
        Set<Id> eligibleIds = previous.keySet();
        List<PartyPublication> rows = [
            SELECT Id, PartyId, Title, PublishedOn, Summary, PublicationDate, PublicationIdentifier, Url,
                   CitationCount, ImpactFactor, ListingPlatformType, Status, PublicationCategory, PartyRoleType,
                   OwnerId, CreatedDate
            FROM PartyPublication
            WHERE Id IN :eligibleIds
            ORDER BY CreatedDate, Id
        ];

        // ------------------------------------------------ [1] validate, [2] group key, map (no DML)
        Map<Id, PubMigOutcome> outcomeById = new Map<Id, PubMigOutcome>();
        Map<Id, Publication> candidateBySource = new Map<Id, Publication>();
        List<PartyPublication> valid = new List<PartyPublication>();
        for (PartyPublication row : rows) {
            PubMigOutcome o = new PubMigOutcome(row.Id);
            o.previous = previous.get(row.Id);
            outcomeById.put(row.Id, o);
            res.outcomes.add(o);

            o.groupKey = PubMigRules.groupKey(row); // recomputed every attempt (§3.2); null if no identifier and no date
            if (row.PublicationDate == null) {
                o.fail(MISSING_PUBLICATION_DATE, MSG_MISSING_DATE);
                continue;
            }
            try {
                candidateBySource.put(row.Id, PubMigRules.toPublication(row));
            } catch (SObjectException e) {
                o.fail(CUSTOM_FIELD_WRITE_FAILED, categoryMessage(row.PublicationCategory, e.getMessage()));
                continue;
            }
            valid.add(row);
        }

        // ------------------------------------------------ [3] existing Publication per key, [4] in-chunk claim, [5] creator
        Set<String> keys = new Set<String>();
        for (PartyPublication row : valid) {
            keys.add(outcomeById.get(row.Id).groupKey);
        }
        Map<String, Id> existingPubByKey = valid.isEmpty() ? new Map<String, Id>() : tracker.existingPublicationByGroupKey(keys);

        // ------------------------------------------------ [3b] Publications the migration didn't create, same identifier (D1-D3)
        // linkedKeys: papers on a Publication the migration didn't create, linked now or by an earlier chunk/run
        Set<String> linkedKeys = new Set<String>();
        Set<String> newlyLinkedKeys = new Set<String>();
        if (!valid.isEmpty() && PubMigConfig.matchesExisting()) {
            linkedKeys = linkedEarlier(existingPubByKey);
            newlyLinkedKeys = linkExisting(valid, outcomeById, existingPubByKey);
            linkedKeys.addAll(newlyLinkedKeys);
            valid = withoutFailed(valid, outcomeById); // AMBIGUOUS_EXISTING_PUBLICATION groups create nothing
        }

        Map<String, List<PartyPublication>> rowsByKey = new Map<String, List<PartyPublication>>();
        Map<String, Id> creatorByKey = new Map<String, Id>();
        List<String> newKeys = new List<String>();
        Set<Id> creatorUserOwners = new Set<Id>();
        for (PartyPublication row : valid) {
            String key = outcomeById.get(row.Id).groupKey;
            if (!rowsByKey.containsKey(key)) {
                rowsByKey.put(key, new List<PartyPublication>());
            }
            rowsByKey.get(key).add(row);
            if (!existingPubByKey.containsKey(key) && !creatorByKey.containsKey(key)) {
                creatorByKey.put(key, row.Id); // first valid row by CreatedDate, Id (§3.5)
                newKeys.add(key);
                if (row.OwnerId != null && row.OwnerId.getSObjectType() == User.SObjectType) {
                    creatorUserOwners.add(row.OwnerId);
                }
            }
        }

        // ------------------------------------------------ DML 1: new Publications
        Map<String, Id> newPubIdByKey = insertPublications(newKeys, creatorByKey, rowsByKey, candidateBySource, outcomeById, creatorUserOwners, res);

        // ------------------------------------------------ SOQL 5: existing Publications
        Set<Id> existingPubIds = new Set<Id>(existingPubByKey.values());
        Map<Id, SObject> existingPubs = new Map<Id, SObject>();
        if (!existingPubIds.isEmpty()) {
            existingPubs = new Map<Id, SObject>(Database.query(
                'SELECT Id, ' + String.join(PubMigRules.PAPER_FIELDS, ', ') + ' FROM Publication WHERE Id IN :existingPubIds'
            ));
        }

        // ------------------------------------------------ DML 2b: fill in blank fields of linked Publications (D4, D10b)
        List<Fill> fills = fillBlankFields(linkedKeys, rowsByKey, candidateBySource, existingPubByKey, existingPubs, outcomeById);

        // ------------------------------------------------ PAPER_FIELD_CONFLICT for non-creator rows
        Map<Id, Id> pubIdBySource = new Map<Id, Id>();
        for (PartyPublication row : valid) {
            PubMigOutcome o = outcomeById.get(row.Id);
            if (o.isFailed()) {
                continue;
            }
            Id pubId = existingPubByKey.containsKey(o.groupKey) ? existingPubByKey.get(o.groupKey) : newPubIdByKey.get(o.groupKey);
            pubIdBySource.put(row.Id, pubId);
            if (linkedKeys.contains(o.groupKey)) {
                // compared with the Publication after the fill-in; a blank on either side isn't a conflict (D4)
                List<String> diffs = PubMigRules.differingNonBlankFields(candidateBySource.get(row.Id), existingPubs.get(pubId));
                if (!diffs.isEmpty()) {
                    o.warn(PAPER_FIELD_CONFLICT,
                        'This record\'s values for ' + String.join(diffs, ', ') + ' differ from Publication ' + pubId +
                        ', which already existed. The Publication was not changed.');
                }
                continue;
            }
            if (creatorByKey.get(o.groupKey) == row.Id) {
                continue;
            }
            SObject reference = existingPubByKey.containsKey(o.groupKey)
                ? existingPubs.get(pubId)
                : candidateBySource.get(creatorByKey.get(o.groupKey));
            if (reference != null) {
                List<String> diffs = PubMigRules.differingFields(candidateBySource.get(row.Id), reference);
                if (!diffs.isEmpty()) {
                    o.warn(PAPER_FIELD_CONFLICT,
                        'This record\'s values for ' + String.join(diffs, ', ') + ' differ from Publication ' + pubId +
                        ', which was created from another record of the same publication. The Publication was not changed.');
                }
            }
        }

        // ------------------------------------------------ [6] SOQL + DML 2: reuse or create Contributors
        Set<Id> linkedPubIds = new Set<Id>();
        Set<Id> newlyLinkedPubIds = new Set<Id>();
        for (String key : linkedKeys) {
            linkedPubIds.add(existingPubByKey.get(key));
            if (newlyLinkedKeys.contains(key)) {
                newlyLinkedPubIds.add(existingPubByKey.get(key));
            }
        }
        Set<Id> newContributorIds = upsertContributors(valid, pubIdBySource, existingPubIds, linkedPubIds, outcomeById, res);

        // ------------------------------------------------ DML 3: persist outcomes (migration fields only)
        res.notRecorded = tracker.record(res.outcomes);
        countLinked(res, newlyLinkedPubIds, fills, outcomeById);

        // ------------------------------------------------ DML 4-5: compensation (§6.3, I9)
        compensate(res, new Set<Id>(newPubIdByKey.values()), newContributorIds);
        return res;
    }

    // ==================================================================== Publications

    private Map<String, Id> insertPublications(
        List<String> newKeys, Map<String, Id> creatorByKey, Map<String, List<PartyPublication>> rowsByKey,
        Map<Id, Publication> candidateBySource, Map<Id, PubMigOutcome> outcomeById, Set<Id> creatorUserOwners, ChunkResult res
    ) {
        Map<String, Id> newPubIdByKey = new Map<String, Id>();
        if (newKeys.isEmpty()) {
            return newPubIdByKey;
        }
        Set<Id> inactiveOwners = creatorUserOwners.isEmpty()
            ? new Set<Id>()
            : new Map<Id, User>([SELECT Id FROM User WHERE Id IN :creatorUserOwners AND IsActive = false]).keySet();
        Id runningUser = UserInfo.getUserId();

        List<Publication> toInsert = new List<Publication>();
        Map<Id, Id> ownerBySource = new Map<Id, Id>();
        for (PartyPublication row : rowsAsList(rowsByKey, newKeys, creatorByKey)) {
            Publication p = candidateBySource.get(row.Id);
            p.OwnerId = PubMigRules.resolveOwner(row.OwnerId, inactiveOwners, runningUser);
            ownerBySource.put(row.Id, row.OwnerId);
            if (hook != null) {
                hook.beforePublicationInsert(row.Id, p);
            }
            toInsert.add(p);
        }

        List<Database.SaveResult> results = Database.insert(toInsert, false);
        for (Integer i = 0; i < results.size(); i++) {
            String key = newKeys[i];
            Id creatorId = creatorByKey.get(key);
            if (results[i].isSuccess()) {
                newPubIdByKey.put(key, results[i].getId());
                res.publicationsCreated++;
                if (inactiveOwners.contains(ownerBySource.get(creatorId))) {
                    outcomeById.get(creatorId).warn(OWNER_INACTIVE_REASSIGNED,
                        'The record owner (' + ownerBySource.get(creatorId) + ') is inactive, so Publication ' + results[i].getId() +
                        ' is owned by the user who ran the migration (' + runningUser + ').');
                }
                continue;
            }
            List<Database.Error> errors = results[i].getErrors();
            String code = PUBLICATION_CREATE_FAILED;
            String message = 'Couldn\'t create Publication: ' + describeErrors(errors) + '. All records for this publication were marked failed.';
            if (touchesField(errors, PubMigRules.CATEGORY_FIELD)) {
                code = CUSTOM_FIELD_WRITE_FAILED;
                message = categoryMessage((String) toInsert[i].get(PubMigRules.CATEGORY_FIELD), describeErrors(errors));
            }
            for (PartyPublication sibling : rowsByKey.get(key)) {
                outcomeById.get(sibling.Id).fail(code, message); // a group shares one paper, so one error (§5)
            }
        }
        return newPubIdByKey;
    }

    /** Creator rows in newKeys order, so toInsert[i] corresponds to newKeys[i]. */
    private static List<PartyPublication> rowsAsList(Map<String, List<PartyPublication>> rowsByKey, List<String> newKeys, Map<String, Id> creatorByKey) {
        List<PartyPublication> creators = new List<PartyPublication>();
        for (String key : newKeys) {
            for (PartyPublication row : rowsByKey.get(key)) {
                if (row.Id == creatorByKey.get(key)) {
                    creators.add(row);
                    break;
                }
            }
        }
        return creators;
    }

    // ==================================================================== Publications made outside the migration (D1-D4)

    /**
     * SOQL 3b. For each key the tracker didn't resolve, looks for Publications with the same DOI (or External
     * Identifier, if that switch is on). One match: the key is added to existingPubByKey and returned as linked.
     * Two or more: every row of the group fails with AMBIGUOUS_EXISTING_PUBLICATION.
     */
    private Set<String> linkExisting(List<PartyPublication> valid, Map<Id, PubMigOutcome> outcomeById, Map<String, Id> existingPubByKey) {
        Boolean byDoi = PubMigConfig.matchByDoi();
        Boolean byExternalId = PubMigConfig.matchByExternalId();
        PubMigExistingMatch.Request req = new PubMigExistingMatch.Request();
        for (PartyPublication row : valid) {
            String key = outcomeById.get(row.Id).groupKey;
            if (!existingPubByKey.containsKey(key)) {
                PubMigExistingMatch.addIfEnabled(req, key, row.PublicationIdentifier, byDoi, byExternalId);
            }
        }
        Set<String> linked = new Set<String>();
        if (req.isEmpty()) {
            return linked;
        }
        PubMigExistingMatch.Result found = PubMigExistingMatch.find(req);
        for (PartyPublication row : valid) {
            PubMigOutcome o = outcomeById.get(row.Id);
            List<Id> matches = found.matches(o.groupKey);
            if (matches.size() == 1) {
                existingPubByKey.put(o.groupKey, matches[0]);
                linked.add(o.groupKey);
            } else if (matches.size() > 1) {
                o.fail(AMBIGUOUS_EXISTING_PUBLICATION,
                    matches.size() + ' Publications already have ' + identifierLabel(req, o.groupKey) + ': ' +
                    String.join(matches, ', ') + '. The migration can\'t tell which one this paper is, so nothing was created. ' +
                    'Merge them into one Publication (or remove the identifier from all but one), then rerun the migration.');
            }
        }
        return linked;
    }

    /**
     * Keys the tracker resolved to a Publication that earlier rows were linked to (PubMigLinkReader). Their rows
     * follow the same rules as the first link: fill-in, lenient conflict check, Contributor reuse in any role.
     * A tracker that isn't a PubMigLinkReader returns none.
     */
    private Set<String> linkedEarlier(Map<String, Id> existingPubByKey) {
        Set<String> keys = new Set<String>();
        if (tracker instanceof PubMigLinkReader) {
            keys.addAll(((PubMigLinkReader) tracker).linkedGroupKeys());
            keys.retainAll(existingPubByKey.keySet());
        }
        return keys;
    }

    /** True if a recorded message shows the row was linked to a Publication the migration didn't create (D2). */
    public static Boolean recordsLink(String message) {
        if (String.isBlank(message)) {
            return false;
        }
        String marker = LINKED_TO_EXISTING_PUBLICATION + ':';
        return message.startsWith(marker) || message.contains('\n' + marker);
    }

    private static String identifierLabel(PubMigExistingMatch.Request req, String key) {
        if (req.doiByKey.containsKey(key)) {
            return 'DOI ' + req.doiByKey.get(key);
        }
        return 'External Identifier ' + req.externalIdByKey.get(key);
    }

    private static List<PartyPublication> withoutFailed(List<PartyPublication> rows, Map<Id, PubMigOutcome> outcomeById) {
        List<PartyPublication> kept = new List<PartyPublication>();
        for (PartyPublication row : rows) {
            if (!outcomeById.get(row.Id).isFailed()) {
                kept.add(row);
            }
        }
        return kept;
    }

    /**
     * DML 2b. Fills in the blank paper fields of each linked Publication from the group's first row in this chunk (D10b) and never
     * changes a non-blank value (D4). Adds LINKED_TO_EXISTING_PUBLICATION to every row of the group and
     * PUBLICATION_FIELDS_FILLED to the row the values came from. On success the in-memory copy in existingPubs is
     * updated, so the conflict check compares later rows with the filled-in values. Fills stay even if a row's
     * status can't be recorded later (D10): they only add data to a record the migration didn't create.
     */
    private List<Fill> fillBlankFields(
        Set<String> linkedKeys, Map<String, List<PartyPublication>> rowsByKey, Map<Id, Publication> candidateBySource,
        Map<String, Id> existingPubByKey, Map<Id, SObject> existingPubs, Map<Id, PubMigOutcome> outcomeById
    ) {
        List<Fill> planned = new List<Fill>();
        List<Publication> toUpdate = new List<Publication>();
        for (String key : linkedKeys) {
            Id pubId = existingPubByKey.get(key);
            Id sourceId = rowsByKey.get(key)[0].Id; // rows are in CreatedDate, Id order
            Publication candidate = candidateBySource.get(sourceId);
            List<String> fields = PubMigRules.fillableFields(candidate, existingPubs.get(pubId));
            if (fields.isEmpty()) {
                continue;
            }
            Publication upd = new Publication(Id = pubId);
            for (String f : fields) {
                upd.put(f, candidate.get(f));
            }
            planned.add(new Fill(pubId, sourceId, fields));
            toUpdate.add(upd);
        }

        Map<Id, String> fillErrorByPub = new Map<Id, String>();
        Map<Id, Fill> doneByPub = new Map<Id, Fill>();
        if (!toUpdate.isEmpty()) {
            List<Database.SaveResult> results = Database.update(toUpdate, false);
            for (Integer i = 0; i < results.size(); i++) {
                Fill f = planned[i];
                if (results[i].isSuccess()) {
                    SObject pub = existingPubs.get(f.publicationId);
                    for (String field : f.fields) {
                        pub.put(field, toUpdate[i].get(field));
                    }
                    doneByPub.put(f.publicationId, f);
                } else {
                    fillErrorByPub.put(f.publicationId, describeErrors(results[i].getErrors()));
                }
            }
        }

        // warnings in reading order: linked, then filled (then conflicts, added by the caller)
        for (String key : linkedKeys) {
            Id pubId = existingPubByKey.get(key);
            String text = 'Linked to Publication ' + pubId + ', which already has this identifier. No new Publication was created.';
            if (fillErrorByPub.containsKey(pubId)) {
                text += ' Its blank fields couldn\'t be filled in: ' + fillErrorByPub.get(pubId) + '.';
            }
            for (PartyPublication row : rowsByKey.get(key)) {
                outcomeById.get(row.Id).warn(LINKED_TO_EXISTING_PUBLICATION, text);
            }
            Fill f = doneByPub.get(pubId);
            if (f != null) {
                outcomeById.get(f.sourceId).warn(PUBLICATION_FIELDS_FILLED,
                    'Filled in blank fields on Publication ' + pubId + ' from this record: ' + String.join(f.fields, ', ') + '.');
            }
        }
        return doneByPub.values();
    }

    /**
     * publicationsLinkedExisting (papers first linked in this chunk; like publicationsCreated, a paper linked by an
     * earlier chunk or run isn't counted again) and fillsNotRecorded, once outcomes are recorded (D10a).
     */
    private static void countLinked(ChunkResult res, Set<Id> linkedPubIds, List<Fill> fills, Map<Id, PubMigOutcome> outcomeById) {
        Set<Id> linkedAndRecorded = new Set<Id>();
        for (PubMigOutcome o : res.outcomes) {
            if (o.isMigrated() && linkedPubIds.contains(o.publicationId) && !res.notRecorded.containsKey(o.sourceId)) {
                linkedAndRecorded.add(o.publicationId);
            }
        }
        res.publicationsLinkedExisting = linkedAndRecorded.size();
        for (Fill f : fills) {
            PubMigOutcome o = outcomeById.get(f.sourceId);
            if (!o.isMigrated() || res.notRecorded.containsKey(f.sourceId)) {
                res.fillsNotRecorded.add('Publication ' + f.publicationId + ': ' + String.join(f.fields, ', ') +
                    ' (from PartyPublication ' + f.sourceId + ')');
            }
        }
    }

    // ==================================================================== Contributors

    private Set<Id> upsertContributors(
        List<PartyPublication> valid, Map<Id, Id> pubIdBySource, Set<Id> existingPubIds, Set<Id> linkedPubIds,
        Map<Id, PubMigOutcome> outcomeById, ChunkResult res
    ) {
        // I4: reuse an existing (PublicationId, ContributorId, ContributorRole)
        // D5: on a linked Publication (made outside the migration), reuse the person's Contributor in any role
        Map<String, Id> existingByKey = new Map<String, Id>();
        Map<String, Id> existingByPerson = new Map<String, Id>();
        if (!existingPubIds.isEmpty()) {
            for (PublicationContributor c : [
                SELECT Id, PublicationId, ContributorId, ContributorRole
                FROM PublicationContributor
                WHERE PublicationId IN :existingPubIds
                ORDER BY CreatedDate, Id
            ]) {
                existingByKey.put(contributorKey(c.PublicationId, c.ContributorId, c.ContributorRole), c.Id);
                String personKey = String.valueOf(c.PublicationId) + '|' + String.valueOf(c.ContributorId);
                if (linkedPubIds.contains(c.PublicationId) && !existingByPerson.containsKey(personKey)) {
                    existingByPerson.put(personKey, c.Id); // oldest first
                }
            }
        }

        // I5: dedupe new contributors inside the chunk
        Map<String, List<Id>> sourcesByNewKey = new Map<String, List<Id>>();
        List<String> newKeys = new List<String>();
        List<PublicationContributor> toInsert = new List<PublicationContributor>();
        for (PartyPublication row : valid) {
            PubMigOutcome o = outcomeById.get(row.Id);
            if (o.isFailed()) {
                continue;
            }
            Id pubId = pubIdBySource.get(row.Id);
            String key = contributorKey(pubId, row.PartyId, row.PartyRoleType);
            if (existingByKey.containsKey(key)) {
                o.migrate(existingByKey.get(key), pubId);
                res.contributorsReused++;
                continue;
            }
            String personKey = String.valueOf(pubId) + '|' + String.valueOf(row.PartyId);
            if (existingByPerson.containsKey(personKey)) {
                o.migrate(existingByPerson.get(personKey), pubId);
                res.contributorsReused++;
                continue;
            }
            if (!sourcesByNewKey.containsKey(key)) {
                sourcesByNewKey.put(key, new List<Id>());
                newKeys.add(key);
                PublicationContributor c = new PublicationContributor(
                    PublicationId = pubId,
                    ContributorId = row.PartyId,
                    ContributorRole = row.PartyRoleType,
                    IsEqualContribution = false
                );
                if (hook != null) {
                    hook.beforeContributorInsert(row.Id, c);
                }
                toInsert.add(c);
            }
            sourcesByNewKey.get(key).add(row.Id);
        }

        Set<Id> created = new Set<Id>();
        if (toInsert.isEmpty()) {
            return created;
        }
        List<Database.SaveResult> results = Database.insert(toInsert, false);
        for (Integer i = 0; i < results.size(); i++) {
            List<Id> sources = sourcesByNewKey.get(newKeys[i]);
            if (results[i].isSuccess()) {
                created.add(results[i].getId());
                res.contributorsCreated++;
                for (Id sourceId : sources) {
                    outcomeById.get(sourceId).migrate(results[i].getId(), toInsert[i].PublicationId);
                }
            } else {
                String message = 'Couldn\'t create Publication Contributor: ' + describeErrors(results[i].getErrors()) + '.';
                for (Id sourceId : sources) {
                    outcomeById.get(sourceId).fail(CONTRIBUTOR_CREATE_FAILED, message);
                }
            }
        }
        return created;
    }

    private static String contributorKey(Id publicationId, Id contributorId, String role) {
        return String.valueOf(publicationId) + '|' + String.valueOf(contributorId) + '|' + (role == null ? '' : role);
    }

    // ==================================================================== Compensation (§6.3)

    /**
     * Deletes records created in THIS transaction that no successfully recorded Migrated row points to:
     *  a. new Contributors of rows whose outcome couldn't be recorded (unless a recorded row shares them)
     *  b. new Publications with no recorded Migrated row (covers contributor failures and record failures)
     * Without this, the next run couldn't find them and would create duplicates.
     */
    private static void compensate(ChunkResult res, Set<Id> newPubIds, Set<Id> newContributorIds) {
        if (newPubIds.isEmpty() && newContributorIds.isEmpty()) {
            return;
        }
        Set<Id> linkedPubIds = new Set<Id>();
        Set<Id> linkedContributorIds = new Set<Id>();
        Map<Id, Id> pubByContributor = new Map<Id, Id>();
        for (PubMigOutcome o : res.outcomes) {
            if (o.contributorId != null) {
                pubByContributor.put(o.contributorId, o.publicationId);
            }
            if (o.isMigrated() && !res.notRecorded.containsKey(o.sourceId)) {
                linkedPubIds.add(o.publicationId);
                linkedContributorIds.add(o.contributorId);
            }
        }

        List<Id> pubsToDelete = new List<Id>();
        for (Id pubId : newPubIds) {
            if (!linkedPubIds.contains(pubId)) {
                pubsToDelete.add(pubId);
            }
        }
        Set<Id> pubsToDeleteSet = new Set<Id>(pubsToDelete);
        List<Id> contributorsToDelete = new List<Id>();
        for (Id contributorId : newContributorIds) {
            if (!linkedContributorIds.contains(contributorId) && !pubsToDeleteSet.contains(pubByContributor.get(contributorId))) {
                contributorsToDelete.add(contributorId); // its Publication stays, so delete it explicitly
            }
        }

        if (!contributorsToDelete.isEmpty()) {
            List<Database.DeleteResult> dr = Database.delete(contributorsToDelete, false);
            for (Integer i = 0; i < dr.size(); i++) {
                if (dr[i].isSuccess()) {
                    res.contributorsCompensated++;
                } else {
                    res.compensationFailures.add('PublicationContributor ' + contributorsToDelete[i] + ': ' + describeErrors(dr[i].getErrors()));
                }
            }
        }
        if (!pubsToDelete.isEmpty()) {
            List<Database.DeleteResult> dr = Database.delete(pubsToDelete, false); // cascades to its contributors
            for (Integer i = 0; i < dr.size(); i++) {
                if (dr[i].isSuccess()) {
                    res.publicationsCompensated++;
                } else {
                    res.compensationFailures.add('Publication ' + pubsToDelete[i] + ': ' + describeErrors(dr[i].getErrors()));
                }
            }
        }
    }

    // ==================================================================== helpers

    public static String describeErrors(List<Database.Error> errors) {
        List<String> parts = new List<String>();
        for (Database.Error e : errors) {
            String part = e.getStatusCode() + ': ' + e.getMessage();
            if (e.getFields() != null && !e.getFields().isEmpty()) {
                part += ' [' + String.join(e.getFields(), ', ') + ']';
            }
            parts.add(part);
        }
        return String.join(parts, '; ');
    }

    private static Boolean touchesField(List<Database.Error> errors, String fieldName) {
        for (Database.Error e : errors) {
            if (e.getFields() == null) {
                continue;
            }
            for (String f : e.getFields()) {
                if (f.equalsIgnoreCase(fieldName)) {
                    return true;
                }
            }
        }
        return false;
    }

    private static String categoryMessage(String value, String error) {
        return 'Couldn\'t write Publication Category \'' + value + '\' to Publication.' + PubMigRules.CATEGORY_FIELD + ': ' + error +
            '. Add the value to the field (or change its type), then rerun the migration.';
    }
}

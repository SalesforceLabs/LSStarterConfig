/**
 * THE SWITCHES. Edit them here, before you deploy the classes (setup guide Step 3).
 *
 * 1. Where does the migration keep its progress (Migrated / Failed / Excluded per record)?
 *
 *   USE_LOG_OBJECT = false  (default) PATH A: five custom fields on PartyPublication.
 *                           The migration UPDATES PartyPublication records (setup guide Step 1, Path A).
 *   USE_LOG_OBJECT = true             PATH B: a separate custom object, PublicationMigrationLog__c.
 *                           PartyPublication is only READ: no field, no update, no trigger, no change event.
 *                           (setup guide Step 1, Path B)
 *
 *   Set it ONCE and don't change it between runs: each path keeps its own record of what was already
 *   migrated, so switching paths in the middle of a migration would create duplicate Publications.
 *   The customer creates the fields (Path A) or the object (Path B). The migration checks for them in start()
 *   and stops with a list of whatever is missing.
 *
 * 2. Should a paper link to a Publication that already exists (created by hand, by an import, or by anything
 *    other than this migration) instead of creating a second one?
 *
 *   MATCH_EXISTING_BY_DOI = true           (default) A paper whose identifier is a DOI links to the existing
 *                           Publication with the same DOI (compared without https://doi.org/ or doi: and ignoring
 *                           case). Blank fields on that Publication are filled in; non-blank fields are never changed.
 *                           If two or more Publications have the DOI, the paper fails with
 *                           AMBIGUOUS_EXISTING_PUBLICATION and nothing is created: merge them, then rerun.
 *   MATCH_EXISTING_BY_EXTERNAL_ID = false  (default) The same for identifiers that aren't DOIs (PMID, NCT number,
 *                           internal numbers), matched on Publication.ExternalIdentifier. Off by default because
 *                           numbers from different schemes can collide. Turn it on only if they are unique.
 *
 *   With both set to false the migration never links to a Publication it didn't create itself. These two may be
 *   changed between runs. Papers with no identifier are never matched automatically; the pre-flight report
 *   lists likely matches for review.
 */
public inherited sharing class PubMigConfig {

    public static final Boolean USE_LOG_OBJECT = false;

    public static final Boolean MATCH_EXISTING_BY_DOI = true;
    public static final Boolean MATCH_EXISTING_BY_EXTERNAL_ID = false;

    // Tests only: override the matching switches without editing them. Null = use the constant.
    @TestVisible
    private static Boolean matchByDoiOverride;
    @TestVisible
    private static Boolean matchByExternalIdOverride;

    /** MATCH_EXISTING_BY_DOI, unless a test overrides it. Code reads this, not the constant. */
    public static Boolean matchByDoi() {
        return matchByDoiOverride != null ? matchByDoiOverride : MATCH_EXISTING_BY_DOI;
    }

    /** MATCH_EXISTING_BY_EXTERNAL_ID, unless a test overrides it. Code reads this, not the constant. */
    public static Boolean matchByExternalId() {
        return matchByExternalIdOverride != null ? matchByExternalIdOverride : MATCH_EXISTING_BY_EXTERNAL_ID;
    }

    /** True if either matching switch is on. */
    public static Boolean matchesExisting() {
        return matchByDoi() || matchByExternalId();
    }

    /** The tracker used by PartyPublicationMigrationBatch() and PubMigPreflightBatch(). */
    public static PubMigTracker tracker() {
        if (USE_LOG_OBJECT) {
            return new PubMigLogTracker();
        }
        return new PartyPublicationFieldTracker();
    }
}

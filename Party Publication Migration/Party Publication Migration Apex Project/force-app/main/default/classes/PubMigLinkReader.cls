/**
 * Optional second interface for a PubMigTracker: tells the engine which of the papers the tracker just
 * resolved point at a Publication the migration didn't create (one an earlier chunk or run linked to, D2).
 * Rows for those papers then follow the linked rules: blanks filled in (D4), lenient conflict check, the
 * person's Contributor reused in any role (D5). Both built-in trackers implement it with no extra SOQL.
 * A custom tracker that doesn't implement it is treated as "nothing was linked earlier": later rows for a
 * linked paper are then handled like rows for a Publication the migration created.
 */
public interface PubMigLinkReader {

    /**
     * Of the group keys returned by the last existingPublicationByGroupKey() call, the ones whose Publication
     * earlier rows were linked to, as recorded by PubMigEngine.recordsLink(message). Empty if none.
     */
    Set<String> linkedGroupKeys();
}

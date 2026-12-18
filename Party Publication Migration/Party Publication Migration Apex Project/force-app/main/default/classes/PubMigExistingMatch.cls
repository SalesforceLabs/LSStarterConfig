/**
 * Finds Publications that already have a given DOI or External Identifier, whoever created them.
 * Used by the engine (link instead of create), the pre-flight report and the duplicate report.
 *
 * One SOQL per call, no DML. SOQL can't normalize, so each DOI is searched in the spellings people usually
 * store (bare, https://doi.org/, http://doi.org/, https://dx.doi.org/, http://dx.doi.org/, doi:); text
 * comparison in SOQL ignores case. Each result is then keyed with PubMigRules.groupKey, the same
 * normalization and hash the source rows use, so a match means "same identifier" exactly as grouping does.
 *
 * Keep the number of identifiers per call at a few hundred (one batch chunk): every DOI adds 7 bind values.
 */
public inherited sharing class PubMigExistingMatch {

    private static final List<String> DOI_PREFIXES = new List<String>{
        '', 'https://doi.org/', 'http://doi.org/', 'https://dx.doi.org/', 'http://dx.doi.org/', 'doi:', 'doi: '
    };

    public class Request {
        /** group key -> bare DOI, searched in Publication.DigitalObjectIdentifier */
        public Map<String, String> doiByKey = new Map<String, String>();
        /** group key -> trimmed identifier, searched in Publication.ExternalIdentifier */
        public Map<String, String> externalIdByKey = new Map<String, String>();

        public Boolean isEmpty() {
            return doiByKey.isEmpty() && externalIdByKey.isEmpty();
        }
    }

    public class Result {
        /** group key -> Publications whose DOI has that key, oldest first, no repeats */
        public Map<String, List<Id>> byDoi = new Map<String, List<Id>>();
        /** group key -> Publications whose External Identifier has that key, oldest first, no repeats */
        public Map<String, List<Id>> byExternalId = new Map<String, List<Id>>();

        /** Matches for a key in either field (a source key is only ever searched in one). */
        public List<Id> matches(String key) {
            List<Id> ids = new List<Id>();
            if (byDoi.containsKey(key)) {
                ids.addAll(byDoi.get(key));
            }
            if (byExternalId.containsKey(key)) {
                for (Id i : byExternalId.get(key)) {
                    if (!ids.contains(i)) {
                        ids.add(i);
                    }
                }
            }
            return ids;
        }
    }

    /**
     * Adds a source row's identifier to the request, if the matching switch for its field is on.
     * Returns false if the identifier isn't searched (blank, placeholder, or its switch is off).
     */
    public static Boolean addIfEnabled(Request req, String key, String rawIdentifier, Boolean byDoi, Boolean byExternalId) {
        PubMigRules.RoutedIdentifier routed = PubMigRules.routeIdentifier(rawIdentifier);
        if (routed == null || key == null) {
            return false;
        }
        if (routed.field == PubMigRules.FIELD_DOI && byDoi) {
            req.doiByKey.put(key, routed.value);
            return true;
        }
        if (routed.field == PubMigRules.FIELD_EXTERNAL_ID && byExternalId) {
            req.externalIdByKey.put(key, routed.value);
            return true;
        }
        return false;
    }

    /** The identifier part of a group key for a value stored on a Publication; null if blank or a placeholder. */
    public static String keyOf(String storedIdentifier) {
        return PubMigRules.groupKey(storedIdentifier, null, null, null);
    }

    public static Result find(Request req) {
        Result res = new Result();
        if (req == null || req.isEmpty()) {
            return res;
        }
        Set<String> dois = new Set<String>();
        for (String bare : req.doiByKey.values()) {
            for (String prefix : DOI_PREFIXES) {
                dois.add(prefix + bare);
            }
        }
        Set<String> externalIds = new Set<String>(req.externalIdByKey.values());

        for (Publication p : [
            SELECT Id, DigitalObjectIdentifier, ExternalIdentifier
            FROM Publication
            WHERE DigitalObjectIdentifier IN :dois OR ExternalIdentifier IN :externalIds
            ORDER BY CreatedDate, Id
        ]) {
            addMatch(res.byDoi, req.doiByKey, keyOf(p.DigitalObjectIdentifier), p.Id);
            addMatch(res.byExternalId, req.externalIdByKey, keyOf(p.ExternalIdentifier), p.Id);
        }
        return res;
    }

    private static void addMatch(Map<String, List<Id>> target, Map<String, String> requested, String key, Id pubId) {
        if (key == null || !requested.containsKey(key)) {
            return;
        }
        if (!target.containsKey(key)) {
            target.put(key, new List<Id>());
        }
        if (!target.get(key).contains(pubId)) {
            target.get(key).add(pubId);
        }
    }
}

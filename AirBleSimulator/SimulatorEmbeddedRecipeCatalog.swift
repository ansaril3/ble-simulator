import Foundation

/// Firmware-style embedded barcode/SKU → recipe rows. When the scanned key matches, the simulator skips `GET /airfryer/recipes/by-barcode`.
enum SimulatorEmbeddedRecipeCatalog {
    private struct Row {
        /// Match after trimming; same rule as cloud lookup (`barcode` or SKU string).
        let barcodeOrSku: String
        let recipeName: String
        let tempC: Int
        let timeSec: Int
        let version: String
    }

    /// Lab / demo rows baked into the “device”. Extend this list like a firmware table.
    private static let rows: [Row] = [
        Row(
            barcodeOrSku: "1",
            recipeName: "Embedded catalog (code 1)",
            tempC: 175,
            timeSec: 900,
            version: "1.0-embedded"
        ),
    ]

    static func response(forLookupKey key: String) -> SimulatorRecipeByBarcodeFetch.Response? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let row = rows.first(where: { $0.barcodeOrSku == k }) else { return nil }
        let body = SimulatorRecipeByBarcodeFetch.Response.RecipeBody(
            temp: row.tempC,
            timeSec: row.timeSec
        )
        return SimulatorRecipeByBarcodeFetch.Response(
            recipeName: row.recipeName,
            recipeBody: body,
            version: row.version
        )
    }
}

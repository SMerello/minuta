import CoreML
import FluidAudio
import Foundation

// minuta-voces <carpeta del modelo> <audio>: quién habla cuándo, en JSON.
// El modelo se carga directo de la carpeta: el cargador de FluidAudio puede descargar o borrar archivos.
func cargar(_ carpeta: URL) throws -> OfflineDiarizerModels {
    func modelo(_ nombre: String, _ unidades: MLComputeUnits) throws -> MLModel {
        let c = MLModelConfiguration()
        c.computeUnits = unidades
        return try MLModel(contentsOf: carpeta.appendingPathComponent(nombre + ".mlmodelc"), configuration: c)
    }
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: carpeta.appendingPathComponent("plda-parameters.json")))
    guard let b64 = (((json as? [String: Any])?["tensors"] as? [String: Any])?["psi"] as? [String: Any])?["data_base64"] as? String,
          let datos = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), datos.count >= 4 else {
        throw CocoaError(.fileReadCorruptFile)
    }
    var psi = [Float](repeating: 0, count: datos.count / 4)
    _ = psi.withUnsafeMutableBytes { datos.copyBytes(to: $0) }
    return OfflineDiarizerModels(segmentationModel: try modelo("Segmentation", .all), fbankModel: try modelo("FBank", .cpuOnly),
                                 embeddingModel: try modelo("Embedding", .all), pldaRhoModel: try modelo("PldaRho", .all),
                                 pldaPsi: psi.map(Double.init), compilationDuration: 0)
}

let a = CommandLine.arguments
guard a.count >= 3 else { print("uso: minuta-voces <modelo> <audio>"); exit(2) }
ModelHub.offlineMode = true
do {
    let m = OfflineDiarizerManager()
    m.initialize(models: try cargar(URL(fileURLWithPath: a[1])))
    let r = try await m.process(URL(fileURLWithPath: a[2]))
    let tramos = r.segments.map { ["de": Double($0.startTimeSeconds), "a": Double($0.endTimeSeconds), "voz": $0.speakerId] as [String: Any] }
    let datos: [String: Any] = ["tramos": tramos, "huellas": (r.speakerDatabase ?? [:]).mapValues { $0.map(Double.init) }]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: datos))
} catch {
    FileHandle.standardError.write(Data("ERROR: \(error)\n".utf8)); exit(1)
}

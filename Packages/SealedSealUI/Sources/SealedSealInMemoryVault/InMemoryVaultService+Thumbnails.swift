import Foundation
import ImageIO
import SealedSealCore
import SealedSealUI
import UniformTypeIdentifiers

/// Made from any picture as it is, neither scaled nor cropped, unlike in a real vault.
extension InMemoryVaultService {
    public func thumbnail(of id: FileID) throws -> Data? {
        try checkUnlocked()
        return thumbnails[id]
    }

    public func foldersWithPicture(among ids: [FileID]) throws -> Set<FileID> {
        try checkUnlocked()
        return Set(ids.filter { thumbnails[$0] != nil })
    }

    public func setThumbnail(_ frame: CGImage, of id: FileID) throws {
        guard try item(id).kind == .video, !isInTrash(id) else { throw VaultError.itemNotFound }
        thumbnails[id] = try Self.jpeg(frame)
    }

    public func setPicture(_ image: CGImage?, ofFolder id: FileID) throws {
        guard try item(id).kind == .folder, !isInTrash(id) else { throw VaultError.itemNotFound }
        thumbnails[id] = try image.map(Self.jpeg)
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw VaultError.storage(code: 0) }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw VaultError.storage(code: 0) }
        return data as Data
    }
}

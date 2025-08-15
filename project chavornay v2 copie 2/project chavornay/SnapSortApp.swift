//
//  SnapSortApp.swift
//  SnapSort — Accueil + Session tri vidéo/photo (+ index global doublons)
//

import SwiftUI
import UIKit
import Photos
import PhotosUI
import AVKit
import AVFoundation
import CoreGraphics

// 🔔 Notifications internes
extension Notification.Name {
    static let triStopPlayback = Notification.Name("TriStopPlayback")
}

// 🔊 Pré-chauffage audio (évite la latence au 1er démarrage)
func warmUpPlaybackAudioSession() {
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers, .defaultToSpeaker])
    try? s.setActive(true, options: [])
}

// MARK: - Thème
extension Color {
    static let ssBG      = Color(red: 12/255, green: 14/255, blue: 16/255)
    static let ssCard    = Color(red: 22/255, green: 24/255, blue: 28/255)
    static let ssStroke  = Color(red: 50/255, green: 54/255, blue: 60/255)
    static let ssText    = Color(red: 240/255, green: 242/255, blue: 245/255)
    static let ssSubt    = Color(red: 170/255, green: 176/255, blue: 184/255)
    static let ssKeep    = Color(red: 34/255,  green: 197/255, blue: 94/255)
    static let ssDelete  = Color(red: 239/255, green: 68/255,  blue: 68/255)
    static let ssFav     = Color(red: 245/255, green: 158/255, blue: 11/255)
}

// MARK: - Router
final class AppRouter: ObservableObject {
    @Published var showSessionSheet = false
    @Published var showTri = false
}

// MARK: - Modèles
enum SessionScope: Equatable, CaseIterable, Identifiable { case all, year, month
    var id: Self { self }
    var title: String { self == .all ? "Tout" : (self == .year ? "Année" : "Mois") }
}

struct SessionFilters {
    var photos = true
    var videos = false
    var live = false
    var screenshots = false
    var bursts = false
    var duplicates = false
}

struct MediaItem: Identifiable, Equatable {
    let id: String
    let asset: PHAsset
    var thumbnail: UIImage?
}

// MARK: - PhotoLibrary (permissions + fetch + miniatures + INDEX GLOBAL)
final class PhotoLibrary: ObservableObject {
    let manager = PHCachingImageManager()
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    // 🔎 Index global doublons
    @Published var globalDuplicateGroups: [[String]] = []
    @Published var globalDuplicateMap: [String:[String]] = [:]
    @Published var buildProgress: Double = 0
    @Published var isBuildingIndex: Bool = false

    func requestAccess(completion: @escaping (Bool)->Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { st in
            DispatchQueue.main.async {
                self.status = st
                completion(st == .authorized || st == .limited)
            }
        }
    }

    func presentLimitedPicker() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited else { return }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let root  = scene.keyWindow?.rootViewController {
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: root)
        }
    }

    // --- Générique (session rapide)
    func fetchAssets(scope: SessionScope,
                     year: Int,
                     month: Int,
                     filters: SessionFilters,
                     limit: Int) -> [PHAsset] {

        let cal = Calendar.current
        let opts = PHFetchOptions()
        var andPreds: [NSPredicate] = []

        // Types larges
        var typePreds: [NSPredicate] = []
        let wantsAnyImages = (filters.photos || filters.live || filters.screenshots || filters.bursts)
        if wantsAnyImages { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)) }
        if filters.videos  { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)) }
        if typePreds.isEmpty { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)) }
        andPreds.append(typePreds.count == 1 ? typePreds[0] : NSCompoundPredicate(orPredicateWithSubpredicates: typePreds))

        // Fenêtre année
        if scope == .year {
            if let sd = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
               let ed = cal.date(from: DateComponents(year: year + 1, month: 1, day: 1)) {
                andPreds.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@", sd as NSDate, ed as NSDate))
            }
        }

        opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: andPreds)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        var candidates: [PHAsset] = []
        PHAsset.fetchAssets(with: opts).enumerateObjects { a, _, _ in candidates.append(a) }

        // Filtre Mois (toutes années)
        var filtered = candidates
        if scope == .month {
            filtered = candidates.filter {
                guard let d = $0.creationDate else { return false }
                return Calendar.current.component(.month, from: d) == month
            }
        }
        return apply(filters: filters, to: filtered, limit: limit)
    }

    /// Miniature sans "flash" (une seule callback)
    func thumbnail(for asset: PHAsset, target: CGSize, completion: @escaping (UIImage?) -> Void) {
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        manager.requestImage(for: asset,
                             targetSize: target,
                             contentMode: .aspectFill,
                             options: opts) { img, _ in completion(img) }
    }
}
extension UIWindowScene { var keyWindow: UIWindow? { windows.first(where: { $0.isKeyWindow }) } }

// MARK: - PhotoLibrary (mois / ce jour-là / smart albums + overviews)
extension PhotoLibrary {

    // Total d'assets correspondant aux filtres (pour % couverture Accueil)
    func countAssets(filters: SessionFilters) -> Int {
        let opts = PHFetchOptions()
        var typePreds: [NSPredicate] = []
        let wantsAnyImages = (filters.photos || filters.live || filters.screenshots || filters.bursts)
        if wantsAnyImages { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)) }
        if filters.videos  { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)) }
        if typePreds.isEmpty { typePreds.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)) }
        opts.predicate = (typePreds.count == 1 ? typePreds[0] : NSCompoundPredicate(orPredicateWithSubpredicates: typePreds))
        return PHAsset.fetchAssets(with: opts).count
    }

    fileprivate func filtered(_ assets: [PHAsset], with filters: SessionFilters) -> [PHAsset] {
        var result: [PHAsset] = []
        for a in assets {
            if a.mediaType == .video {
                if filters.videos { result.append(a) }
                continue
            }
            let isLive       = a.mediaSubtypes.contains(.photoLive)
            let isScreenshot = a.mediaSubtypes.contains(.photoScreenshot)
            let isBurst      = (a.burstIdentifier != nil)
            var include = false
            if filters.photos && !isLive && !isScreenshot && !isBurst { include = true }
            if filters.live && isLive { include = true }
            if filters.screenshots && isScreenshot { include = true }
            if filters.bursts && isBurst { include = true }
            if include { result.append(a) }
        }
        return result
    }

    fileprivate func apply(filters: SessionFilters, to assets: [PHAsset], limit: Int) -> [PHAsset] {
        var result = filtered(assets, with: filters)
        if result.isEmpty { return [] }
        result.shuffle()
        if result.count > limit { result = Array(result.prefix(limit)) }
        return result
    }

    // MARK: Mois (assets & aperçus)
    private func allAssets(year: Int, month: Int) -> [PHAsset] {
        let cal = Calendar.current
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        guard
            let start = cal.date(from: DateComponents(year: year, month: month, day: 1)),
            let end   = cal.date(byAdding: DateComponents(month: 1), to: start)
        else { return [] }

        opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate)
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(with: opts).enumerateObjects { a,_,_ in assets.append(a) }
        return assets
    }

    func monthOverview(year: Int,
                       month: Int,
                       filters: SessionFilters,
                       thumbs: Int = 3,
                       completion: @escaping (_ count: Int, _ images: [UIImage]) -> Void)
    {
        let raw = allAssets(year: year, month: month)
        let filteredAssets = filtered(raw, with: filters)
        let count = filteredAssets.count
        if count == 0 { completion(0, []); return }

        let pick = Array(filteredAssets.prefix(thumbs))
        let group = DispatchGroup()
        var imgs: [UIImage] = []
        for a in pick {
            group.enter()
            thumbnail(for: a, target: CGSize(width: 900, height: 900)) { img in
                if let img { imgs.append(img) }
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(count, imgs) }
    }

    func fetchAssets(year: Int, month: Int, filters: SessionFilters, limit: Int) -> [PHAsset] {
        let a = allAssets(year: year, month: month)
        return apply(filters: filters, to: a, limit: limit)
    }

    // MARK: « Ce jour-là » (toutes années)
    private func allAssets(month: Int, day: Int) -> [PHAsset] {
        let cal = Calendar.current
        let nowYear = cal.component(.year, from: Date())
        let firstYear = 2007

        var orPreds: [NSPredicate] = []
        for y in firstYear...nowYear {
            guard let start = cal.date(from: DateComponents(year: y, month: month, day: day)),
                  let end   = cal.date(byAdding: .day, value: 1, to: start) else { continue }
            orPreds.append(NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate))
        }

        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if !orPreds.isEmpty { opts.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: orPreds) }

        var assets: [PHAsset] = []
        PHAsset.fetchAssets(with: opts).enumerateObjects { a,_,_ in assets.append(a) }
        return assets
    }

    func dayOverview(month: Int,
                     day: Int,
                     filters: SessionFilters,
                     thumbs: Int = 3,
                     completion: @escaping (_ count: Int, _ images: [UIImage]) -> Void)
    {
        let raw = allAssets(month: month, day: day)
        let filteredAssets = filtered(raw, with: filters)
        let count = filteredAssets.count
        if count == 0 { completion(0, []); return }

        let pick = Array(filteredAssets.prefix(thumbs))
        let group = DispatchGroup()
        var imgs: [UIImage] = []
        for a in pick {
            group.enter()
            thumbnail(for: a, target: CGSize(width: 800, height: 800)) { img in
                if let img { imgs.append(img) }
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(count, imgs) }
    }

    func fetchAssetsOnDay(month: Int, day: Int, filters: SessionFilters, limit: Int) -> [PHAsset] {
        let a = allAssets(month: month, day: day)
        return apply(filters: filters, to: a, limit: limit)
    }

    // MARK: Albums intelligents (aperçus & fetch)
    func smartAlbumOverview(_ subtype: PHAssetCollectionSubtype,
                            filters: SessionFilters,
                            thumbs: Int = 3,
                            completion: @escaping (_ count: Int, _ images: [UIImage]) -> Void)
    {
        let collections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
        guard let col = collections.firstObject else { completion(0, []); return }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(in: col, options: opts).enumerateObjects { a,_,_ in assets.append(a) }

        let filteredAssets = filtered(assets, with: filters)
        let count = filteredAssets.count
        if count == 0 { completion(0, []); return }

        let pick = Array(filteredAssets.prefix(thumbs))
        let group = DispatchGroup()
        var imgs: [UIImage] = []
        for a in pick {
            group.enter()
            thumbnail(for: a, target: CGSize(width: 700, height: 700)) { img in
                if let img { imgs.append(img) }
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(count, imgs) }
    }

    func fetchSmartAlbum(_ subtype: PHAssetCollectionSubtype,
                         filters: SessionFilters,
                         limit: Int) -> [PHAsset] {
        let collections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
        guard let col = collections.firstObject else { return [] }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(in: col, options: opts).enumerateObjects { a, _, _ in assets.append(a) }
        return apply(filters: filters, to: assets, limit: limit)
    }
}

// MARK: - INDEX GLOBAL — wrapper public + impl privée
extension PhotoLibrary {

    /// À appeler une fois (ex: au démarrage). Thread-safe.
    func performBuildIndex(includeVideos: Bool = false) {
        guard !isBuildingIndex else { return }
        isBuildingIndex = true
        globalDuplicateGroups = []
        globalDuplicateMap = [:]
        buildProgress = 0
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.buildIndex(includeVideos: includeVideos)
        }
    }

    /// Construction *robuste* de l'index (chunks + images réduites).
    /// aHash/dHash sur vignettes 128px, LSH (bands 16 bits), seuils 8/8.
    private func buildIndex(includeVideos: Bool) {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if !includeVideos {
            opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        }
        let all = PHAsset.fetchAssets(with: opts)
        let total = all.count
        if total == 0 {
            DispatchQueue.main.async {
                self.globalDuplicateGroups = []
                self.globalDuplicateMap = [:]
                self.isBuildingIndex = false
                self.buildProgress = 1
            }
            return
        }

        // Config requêtes : thumbnail petite, synchro (on n'est PAS sur main thread)
        let imageReqOpts = PHImageRequestOptions()
        imageReqOpts.isNetworkAccessAllowed = true
        imageReqOpts.deliveryMode = .fastFormat
        imageReqOpts.resizeMode = .fast
        imageReqOpts.isSynchronous = true
        let target = CGSize(width: 128, height: 128)

        struct HItem { let id: String; let a: UInt64; let d: UInt64 }
        var hashed: [HItem] = []
        hashed.reserveCapacity(min(total, 200_000))

        let chunks = 400
        for base in stride(from: 0, to: total, by: chunks) {
            autoreleasepool {
                let end = min(base + chunks, total)
                var local: [HItem] = []; local.reserveCapacity(end - base)

                for i in base..<end {
                    let asset = all.object(at: i)
                    if asset.mediaType == .video && !includeVideos { continue }

                    var img: UIImage?
                    self.manager.requestImage(for: asset,
                                              targetSize: target,
                                              contentMode: .aspectFill,
                                              options: imageReqOpts) { image, _ in
                        img = image
                    }

                    if let ui = img {
                        let ah = PerceptualHash.aHash(ui)
                        let dh = PerceptualHash.dHash(ui)
                        local.append(.init(id: asset.localIdentifier, a: ah, d: dh))
                    }

                    if (i & 0xFF) == 0 || i == (end - 1) {
                        let p = Double(i + 1) / Double(total)
                        DispatchQueue.main.async { self.buildProgress = p }
                    }
                }

                hashed.append(contentsOf: local)
            }
        }

        // LSH + Union-Find
        let bitsPerBand = 16
        let aMax = 8, dMax = 8

        let bucketsA = Buckets64(bitsPerBand: bitsPerBand)
        let bucketsD = Buckets64(bitsPerBand: bitsPerBand)
        for (idx, h) in hashed.enumerated() {
            bucketsA.add(h.a, index: idx)
            bucketsD.add(h.d, index: idx)
        }

        var uf = UnionFind(count: hashed.count)
        for i in 0..<hashed.count {
            var cand = Set<Int>()
            cand.formUnion(bucketsA.candidates(for: hashed[i].a))
            cand.formUnion(bucketsD.candidates(for: hashed[i].d))
            for j in cand where j > i {
                let ha = (hashed[i].a ^ hashed[j].a).nonzeroBitCount
                let hd = (hashed[i].d ^ hashed[j].d).nonzeroBitCount
                if ha <= aMax && hd <= dMax { uf.union(i, j) }
            }
        }

        var byRoot: [Int:[Int]] = [:]
        for i in 0..<hashed.count { byRoot[uf.find(i), default: []].append(i) }

        var map: [String:[String]] = [:]
        var groups: [[String]] = []
        for (_, idxs) in byRoot {
            guard idxs.count >= 2 else { continue }
            let ids = idxs.map { hashed[$0].id }
            groups.append(ids)
            for id in ids { map[id] = ids.filter { $0 != id } }
        }

        DispatchQueue.main.async {
            self.globalDuplicateGroups = groups
            self.globalDuplicateMap = map
            self.isBuildingIndex = false
            self.buildProgress = 1
        }
    }
}

// MARK: - Estimation légère (safe) du poids
extension PHAsset {
    var ssHeuristicBytes: Int64 {
        switch mediaType {
        case .image:
            let mp = Double(pixelWidth * pixelHeight) / 1_000_000.0
            let perMP = 650_000.0
            return Int64(mp * perMP)
        case .video:
            let maxSide = max(pixelWidth, pixelHeight)
            let bitrate: Double
            if maxSide >= 3840 { bitrate = 45_000_000 }
            else if maxSide >= 1920 { bitrate = 16_000_000 }
            else { bitrate = 6_000_000 }
            return Int64((bitrate * duration) / 8.0)
        default:
            return 0
        }
    }
}

// MARK: - SessionVM (inclut détection doublons *session*)
enum TriAction { case kept(item: MediaItem, index: Int), deleted(item: MediaItem, index: Int), favored(item: MediaItem, index: Int, previous: Bool), batchMarked(assets: [PHAsset], bytes: Int) }

final class SessionVM: ObservableObject {
    @Published var items: [MediaItem] = []
    @Published var currentIndex: Int = 0

    // --- Doublons (session) ---
    @Published var duplicateDetectionEnabled: Bool = true
    @Published var sessionDuplicateMap: [String:[String]] = [:]
    @Published var duplicateGroupsIDs: [[String]] = []

    @Published var initialCount: Int = 0
    @Published var pendingDelete: [PHAsset] = []
    @Published var estimatedPendingBytes: Int = 0

    private var history: [TriAction] = []
    private var recomputeWorkItem: DispatchWorkItem?

    private let aMax = 8
    private let dMax = 8
    private let bitsPerBand = 16

    @AppStorage("ss_isPro") private var isPro: Bool = false
    @AppStorage("ss_trialRemaining") private var trialRemaining: Int = 10
    @AppStorage("ss_totalFreedBytes") private var totalFreedBytes: Int = 0
    @AppStorage("ss_streakDays") private var streakDays: Int = 0
    @AppStorage("ss_totalReviewed") private var totalReviewed: Int = 0
    @AppStorage("ss_seenIDsRaw") private var seenIDsRaw: String = ""

    private func markReviewedIfNew(_ id: String) {
        var set = Set(seenIDsRaw.split(separator: ",").map(String.init))
        if !set.contains(id) {
            set.insert(id)
            seenIDsRaw = set.joined(separator: ",")
            totalReviewed += 1
        }
    }

    var processed: Int { max(0, initialCount - items.count) }
    var remaining: Int { max(0, items.count) }
    var marked: Int { pendingDelete.count }
    var progress: Double { initialCount > 0 ? Double(processed)/Double(initialCount) : 0 }

    var pendingFreedBytesText: String { formatBytes(estimatedPendingBytes) }
    var totalFreedBytesText: String   { formatBytes(totalFreedBytes) }

    func reset(with assets: [PHAsset], library: PhotoLibrary) {
        currentIndex = 0
        pendingDelete.removeAll()
        history.removeAll()
        estimatedPendingBytes = 0
        sessionDuplicateMap = [:]
        duplicateGroupsIDs = []

        initialCount = assets.count
        items = assets.map { MediaItem(id: $0.localIdentifier, asset: $0, thumbnail: nil) }

        let target = CGSize(width: 900, height: 900)
        for i in items.indices {
            library.thumbnail(for: items[i].asset, target: target) { [weak self] img in
                guard let self else { return }
                DispatchQueue.main.async {
                    if i < self.items.count { self.items[i].thumbnail = img }
                    self.scheduleDuplicateRecompute()
                }
            }
        }
        scheduleDuplicateRecompute()
    }

    private func spendTrialIfNeeded() { if !isPro && trialRemaining > 0 { trialRemaining -= 1 } }

    func keep() {
        guard currentIndex < items.count else { return }
        let it = items[currentIndex]
        history.append(.kept(item: it, index: currentIndex))
        items.remove(at: currentIndex)
        if currentIndex >= items.count { currentIndex = max(0, items.count - 1) }
        spendTrialIfNeeded()
        markReviewedIfNew(it.id)
    }

    func deleteMark() {
        guard currentIndex < items.count else { return }
        let it = items[currentIndex]
        pendingDelete.append(it.asset)
        estimatedPendingBytes &+= Int(it.asset.ssHeuristicBytes)
        history.append(.deleted(item: it, index: currentIndex))
        items.remove(at: currentIndex)
        if currentIndex >= items.count { currentIndex = max(0, items.count - 1) }
        spendTrialIfNeeded()
        markReviewedIfNew(it.id)
    }

    func favoriteToggle() {
        guard currentIndex < items.count else { return }
        let it = items[currentIndex]
        let previous = it.asset.isFavorite
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: it.asset).isFavorite = !previous
        }) { [weak self] ok, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.history.append(.favored(item: it, index: self.currentIndex, previous: previous))
                    self.items.remove(at: self.currentIndex)
                    if self.currentIndex >= self.items.count { self.currentIndex = max(0, self.items.count - 1) }
                    self.markReviewedIfNew(it.id)
                }
            }
        }
        spendTrialIfNeeded()
    }

    func commitDeletes() {
        guard !pendingDelete.isEmpty else { return }
        let toDelete = pendingDelete
        pendingDelete.removeAll()

        let liveEstimate = estimatedPendingBytes
        estimatedPendingBytes = 0

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var exactBytes: Int64 = 0
            for a in toDelete {
                for r in PHAssetResource.assetResources(for: a) {
                    if let s = r.value(forKey: "fileSize") as? Int64 { exactBytes &+= s }
                }
            }

            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets(toDelete as NSArray)
            }) { ok, err in
                DispatchQueue.main.async {
                    if ok {
                        self.totalFreedBytes &+= Int(exactBytes)
                    } else {
                        print("Delete error:", err?.localizedDescription ?? "")
                        self.pendingDelete.append(contentsOf: toDelete)
                        self.estimatedPendingBytes &+= liveEstimate
                    }
                }
            }
        }
    }

    func undo() {
        guard let action = history.popLast() else { return }
        switch action {
        case .kept(let item, let index):
            items.insert(item, at: min(index, items.count)); currentIndex = index
        case .deleted(let item, let index):
            if let i = pendingDelete.firstIndex(of: item.asset) { pendingDelete.remove(at: i) }
            estimatedPendingBytes &-= Int(max(0, item.asset.ssHeuristicBytes))
            items.insert(item, at: min(index, items.count)); currentIndex = index
        case .favored(let item, let index, let previous):
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest(for: item.asset).isFavorite = previous
            }) { _, _ in }
            items.insert(item, at: min(index, items.count)); currentIndex = index
        case .batchMarked(let assets, let bytes):
            // Annule l'ajout en attente: retire ces assets et corrige l'estimation
            for a in assets {
                if let i = pendingDelete.firstIndex(of: a) { pendingDelete.remove(at: i) }
            }
            estimatedPendingBytes &-= max(0, bytes)
        }
    }

    // MARK: - Duplicates (session aHash/dHash 8/8 + LSH)
    private func scheduleDuplicateRecompute() {
        guard duplicateDetectionEnabled else {
            DispatchQueue.main.async { self.sessionDuplicateMap = [:]; self.duplicateGroupsIDs = [] }
            return
        }
        recomputeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.recomputeDuplicatesNow() }
        recomputeWorkItem = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    private func recomputeDuplicatesNow() {
        struct HItem { let id: String; let a: UInt64; let d: UInt64 }
        var hashed: [HItem] = []

        for it in items where it.asset.mediaType == .image {
            if let img = it.thumbnail {
                let ah = PerceptualHash.aHash(img)
                let dh = PerceptualHash.dHash(img)
                hashed.append(.init(id: it.id, a: ah, d: dh))
            }
        }

        guard hashed.count >= 2 else {
            DispatchQueue.main.async { self.sessionDuplicateMap = [:]; self.duplicateGroupsIDs = [] }
            return
        }

        let bucketsA = Buckets64(bitsPerBand: bitsPerBand)
        let bucketsD = Buckets64(bitsPerBand: bitsPerBand)
        for (idx, h) in hashed.enumerated() { bucketsA.add(h.a, index: idx); bucketsD.add(h.d, index: idx) }

        var uf = UnionFind(count: hashed.count)
        for i in 0..<hashed.count {
            var cand = Set<Int>()
            cand.formUnion(bucketsA.candidates(for: hashed[i].a))
            cand.formUnion(bucketsD.candidates(for: hashed[i].d))
            for j in cand where j > i {
                let ha = (hashed[i].a ^ hashed[j].a).nonzeroBitCount
                let hd = (hashed[i].d ^ hashed[j].d).nonzeroBitCount
                if ha <= aMax && hd <= dMax { uf.union(i, j) }
            }
        }

        var byRoot: [Int:[Int]] = [:]
        for i in 0..<hashed.count { byRoot[uf.find(i), default: []].append(i) }

        var map: [String:[String]] = [:]
        var groups: [[String]] = []
        for (_, idxs) in byRoot {
            guard idxs.count >= 2 else { continue }
            let ids = idxs.map { hashed[$0].id }
            groups.append(ids)
            for id in ids { map[id] = ids.filter { $0 != id } }
        }

        DispatchQueue.main.async {
            self.sessionDuplicateMap = map
            self.duplicateGroupsIDs = groups
        }
    }

    // Helpers: actions par id local (utilisées dans CompareView)
    func keep(id: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            keep()
        }
    }
    func deleteMark(id: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            deleteMark()
        }
    }

    /// Ajoute des assets à la liste de suppression en attente (hors session incluse)
    func markPendingDelete(assets: [PHAsset]) {
        var set = Set(pendingDelete.map { $0.localIdentifier })
        var addedBytes = 0
        var actuallyAdded: [PHAsset] = []
        for a in assets {
            let id = a.localIdentifier
            if set.contains(id) { continue }
            pendingDelete.append(a)
            set.insert(id)
            actuallyAdded.append(a)
            addedBytes &+= Int(a.ssHeuristicBytes)
        }
        if addedBytes > 0 {
            estimatedPendingBytes &+= addedBytes
            history.append(.batchMarked(assets: actuallyAdded, bytes: addedBytes))
        }
    }
}

// MARK: - App
@main
struct SnapSortApp: App {
    @AppStorage("ss_onboardingDone") private var onboardingDone: Bool = false
    @AppStorage("ss_trialRemaining") private var trialRemaining: Int = 10
    @AppStorage("ss_isPro")          private var isPro: Bool = false

    @StateObject var router = AppRouter()
    @StateObject var library = PhotoLibrary()
    @StateObject var session = SessionVM()

    var body: some Scene {
        WindowGroup {
            Group {
                if !isPro && !onboardingDone {
                    OnboardingPaywallView()
                } else {
                    NavigationStack { HomeHubView() }
                        .environmentObject(router)
                        .environmentObject(library)
                        .environmentObject(session)
                }
            }
            .preferredColorScheme(.dark)
            .tint(.ssText)
            .background(Color.ssBG)
        }
    }
}

// MARK: - Onboarding Paywall (identique)
struct OnboardingPaywallView: View {
    @AppStorage("ss_onboardingDone") private var onboardingDone: Bool = false
    @AppStorage("ss_trialRemaining") private var trialRemaining: Int = 10
    @AppStorage("ss_isPro")          private var isPro: Bool = false

    var body: some View {
        ZStack {
            Color.ssBG.ignoresSafeArea()
            VStack(spacing: 24) {
                Spacer().frame(height: 12)
                Text("SnapSort").font(.largeTitle.bold()).foregroundColor(.ssText)

                VStack(spacing: 10) {
                    Text("Triez votre pellicule en gestes simples")
                    Text("100% local. Rien n'est envoyé.")
                    Text("Suppression réversible 30 jours.")
                }
                .font(.callout).foregroundColor(.ssSubt).multilineTextAlignment(.center)

                RoundedRectangle(cornerRadius: 20).fill(Color.ssCard)
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.ssStroke))
                    .frame(height: 160)
                    .overlay(
                        VStack(spacing: 8) {
                            Text("Essai gratuit").font(.title3.bold()).foregroundColor(.ssText)
                            Text("Testez avec 10 actions (une seule fois)").foregroundColor(.ssSubt)
                            Button {
                                trialRemaining = 10; onboardingDone = true
                            } label: {
                                Text("Essayer maintenant")
                                    .font(.headline).foregroundColor(.ssBG)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.ssText))
                            }
                            .padding(.top, 8)
                        }
                        .padding(16)
                    )
                    .padding(.horizontal, 20)

                RoundedRectangle(cornerRadius: 20).fill(Color.ssCard)
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.ssStroke))
                    .frame(height: 180)
                    .overlay(
                        VStack(spacing: 10) {
                            Text("Débloquez tout à vie").font(.title3.bold()).foregroundColor(.ssText)
                            Text("Doublons ML, Comparer, vidéos/Live, sessions illimitées")
                                .multilineTextAlignment(.center).foregroundColor(.ssSubt)
                            Button {
                                isPro = true; onboardingDone = true
                            } label: {
                                Text("Acheter maintenant")
                                    .font(.headline).foregroundColor(.ssBG)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.ssText))
                            }
                        }
                        .padding(16)
                    )
                    .padding(.horizontal, 20)

                Button { } label: { Text("Restaurer achats").foregroundColor(.ssText).opacity(0.9) }

                Spacer()
                Text("Confidentialité • Conditions • Remboursement")
                    .font(.footnote).foregroundColor(.ssSubt).padding(.bottom, 16)
            }
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - Accueil

struct MonthCardVM: Identifiable {
    let id = UUID()
    let month: Int
    let title: String
    var count: Int = 0
    var thumbs: [UIImage] = []
}

struct DayCardVM: Identifiable {
    let id = UUID()
    let month: Int
    let day: Int
    let title: String
    var count: Int = 0
    var thumbs: [UIImage] = []
}

struct HomeHubView: View {
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var library: PhotoLibrary
    @EnvironmentObject var session: SessionVM

    @AppStorage("ss_totalFreedBytes") private var totalFreedBytes: Int = 0
    @AppStorage("ss_streakDays") private var streakDays: Int = 0
    @AppStorage("ss_totalReviewed") private var totalReviewed: Int = 0

    private let focusYear = 2020

    @State private var months: [MonthCardVM] = (1...12).map {
        MonthCardVM(month: $0, title: Calendar.current.monthSymbols[$0-1].capitalized)
    }

    @State private var weekDays: [DayCardVM] = []
    @State private var utilThumbs: [String:[UIImage]] = [:]
    @State private var totalAssets: Int = 0

    private var percentCovered: Double {
        totalAssets > 0 ? Double(min(totalReviewed, totalAssets)) / Double(totalAssets) : 0
    }

    var body: some View {
        ZStack {
            Color.ssBG.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Top bar
                    HStack {
                        NavigationLink { SettingsView() } label: {
                            Image(systemName: "gearshape").font(.title2).foregroundColor(.ssText)
                        }
                        Spacer()
                        Button("Invite") { }
                            .foregroundColor(.ssText.opacity(0.9))
                            .font(.subheadline.bold())
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 8)

                    CoverageHeroCard(percent: percentCovered, spaceSaved: formatBytes(totalFreedBytes), streak: streakDays)

                    SectionHeader("Cette semaine, ce jour-là")
                    OnThisWeekRow(days: weekDays) { day in startQuickDay(month: day.month, day: day.day) }

                    SectionHeader("Trier \(focusYear)")
                    MonthTileRow(months: months) { m in startQuickMonth(month: m, year: focusYear) }

                    SectionHeader("Utilitaires")
                    UtilitiesRow(
                        actions: [
                            ("Récent",   "clock"),
                            ("Favoris",  "heart"),
                            ("Captures", "crop"),
                            ("Mélanger", "shuffle")
                        ],
                        previews: utilThumbs
                    ) { name in
                        switch name {
                        case "Mélanger":
                            var f = SessionFilters(); f.photos = true; f.videos = true
                            let a = library.fetchAssets(scope: .all, year: 0, month: 0, filters: f, limit: 180)
                            start(with: a)
                        case "Récent":
                            var f = SessionFilters(); f.photos = true; f.videos = true
                            let a = library.fetchAssets(scope: .all, year: 0, month: 0, filters: f, limit: 220)
                            start(with: a)
                        case "Favoris":
                            var f = SessionFilters(); f.photos = true; f.videos = true
                            let a = library.fetchSmartAlbum(.smartAlbumFavorites, filters: f, limit: 220)
                            start(with: a)
                        case "Captures":
                            var f = SessionFilters(); f.photos = false; f.screenshots = true
                            let a = library.fetchSmartAlbum(.smartAlbumScreenshots, filters: f, limit: 220)
                            start(with: a)
                        default: break
                        }
                    }

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 16)
            }

            // CTA bas
            VStack(spacing: 8) {
                Spacer()
                Button { ensureAccess { router.showSessionSheet = true } } label: {
                    Text("Lancer une session")
                        .font(.headline)
                        .foregroundColor(.ssText)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.ssText, lineWidth: 1))
                }
                .padding(.horizontal, 20)

                if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
                    Button("Choisir plus de photos…") { library.presentLimitedPicker() }
                        .font(.footnote)
                        .foregroundColor(.ssText.opacity(0.8))
                        .padding(.bottom, 8)
                }
            }
            .padding(.bottom, 12)
        }
        .onAppear {
            buildWeek()
            loadOnThisWeekOverviews()
            loadMonthOverviews()
            loadUtilityPreviews()
            loadCounts()

            // ⬇️ lance l'index global si pas déjà en cours
            if !library.isBuildingIndex && library.globalDuplicateMap.isEmpty {
                library.performBuildIndex(includeVideos: false)
            }
        }
        .sheet(isPresented: $router.showSessionSheet) {
            SessionSheet()
                .presentationDetents([.fraction(0.6), .large])
                .presentationCornerRadius(24)
        }
        .fullScreenCover(isPresented: $router.showTri) { TriSessionView() }
    }

    // MARK: Charges Accueil
    private func buildWeek() {
        let cal = Calendar.current
        let df = DateFormatter(); df.locale = Locale(identifier: "fr_FR"); df.dateFormat = "d MMM"
        weekDays = (0..<7).compactMap { off in
            guard let date = cal.date(byAdding: .day, value: -off, to: Date()) else { return nil }
            return DayCardVM(
                month: cal.component(.month, from: date),
                day:   cal.component(.day, from: date),
                title: df.string(from: date).capitalized
            )
        }
    }

    private func loadOnThisWeekOverviews() {
        ensureAccess {
            var f = SessionFilters(); f.photos = true; f.videos = true
            for idx in weekDays.indices {
                let d = weekDays[idx]
                library.dayOverview(month: d.month, day: d.day, filters: f, thumbs: 3) { count, images in
                    if idx < weekDays.count { weekDays[idx].count = count; weekDays[idx].thumbs = images }
                }
            }
        }
    }

    private func loadMonthOverviews() {
        ensureAccess {
            var f = SessionFilters(); f.photos = true; f.videos = true
            for m in 1...12 {
                library.monthOverview(year: focusYear, month: m, filters: f, thumbs: 3) { count, images in
                    if let idx = months.firstIndex(where: { $0.month == m }) {
                        months[idx].count = count; months[idx].thumbs = images
                    }
                }
            }
        }
    }

    private func loadUtilityPreviews() {
        ensureAccess {
            var both = SessionFilters(); both.photos = true; both.videos = true
            library.smartAlbumOverview(.smartAlbumRecentlyAdded, filters: both, thumbs: 3) { _, images in
                utilThumbs["Récent"] = images
            }
            library.smartAlbumOverview(.smartAlbumFavorites, filters: both, thumbs: 3) { _, images in
                utilThumbs["Favoris"] = images
            }
            var scr = SessionFilters(); scr.photos = false; scr.screenshots = true
            library.smartAlbumOverview(.smartAlbumScreenshots, filters: scr, thumbs: 3) { _, images in
                utilThumbs["Captures"] = images
            }
        }
    }

    private func loadCounts() {
        ensureAccess {
            var both = SessionFilters(); both.photos = true; both.videos = true
            totalAssets = library.countAssets(filters: both)
        }
    }

    // MARK: Quick starts
    private func startQuickMonth(month: Int, year: Int) {
        ensureAccess {
            var f = SessionFilters(); f.photos = true; f.videos = true
            let assets = library.fetchAssets(year: year, month: month, filters: f, limit: 220)
            start(with: assets)
        }
    }

    private func startQuickDay(month: Int, day: Int) {
        ensureAccess {
            var f = SessionFilters(); f.photos = true; f.videos = true
            let assets = library.fetchAssetsOnDay(month: month, day: day, filters: f, limit: 220)
            start(with: assets)
        }
    }

    private func start(with assets: [PHAsset]) {
        warmUpPlaybackAudioSession()
        for a in assets.prefix(3) where a.mediaType == .video { VideoPreloader.shared.preload(a) }
        session.reset(with: assets, library: library)
        router.showTri = true
    }

    private func ensureAccess(_ action: @escaping () -> Void) {
        let st = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch st {
        case .authorized, .limited: action()
        case .notDetermined: library.requestAccess { ok in if ok { action() } }
        default:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }
}

// MARK: - Settings
struct SettingsView: View {
    var body: some View {
        List {
            Section("Général") {
                Toggle("Haptique", isOn: .constant(true))
                Toggle("Réduire les animations", isOn: .constant(false))
            }
            Section("À propos") {
                Label("SnapSort", systemImage: "info.circle")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.ssBG)
        .navigationTitle("Paramètres")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Accueil — composants (UI)
struct CoverageHeroCard: View {
    var percent: Double; var spaceSaved: String; var streak: Int
    @State private var animate = false
    var body: some View {
        RoundedRectangle(cornerRadius: 28)
            .fill(Color.ssCard)
            .overlay(RoundedRectangle(cornerRadius: 28).stroke(Color.ssStroke, lineWidth: 1))
            .frame(height: 180)
            .overlay(
                HStack(spacing: 22) {
                    ZStack {
                        Circle().stroke(Color.ssStroke.opacity(0.35), lineWidth: 14)
                        Circle()
                            .trim(from: 0, to: CGFloat(min(max(percent,0),1)))
                            .stroke(Color.ssText, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.easeOut(duration: 0.7), value: animate)
                        VStack(spacing: 2) {
                            Text("\(Int(percent*100))%").font(.title3.bold()).foregroundColor(.ssText)
                            Text("de la galerie").font(.caption).foregroundColor(.ssSubt)
                        }
                    }
                    .frame(width: 120, height: 120)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("🧹").baselineOffset(-2)
                            Text(spaceSaved).font(.title2.bold()).foregroundColor(.ssText)
                            Text("libérés").font(.subheadline).foregroundColor(.ssSubt)
                        }
                        Text("Depuis l'utilisation de SnapSort").font(.footnote).foregroundColor(.ssSubt)
                            .fixedSize(horizontal: false, vertical: true).padding(.bottom, 2)
                        Text("Streak \(streak) jours 🔥")
                            .font(.subheadline.weight(.semibold)).foregroundColor(.ssText)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10).stroke(Color.ssText, lineWidth: 1))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 28)
                .padding(.leading, 6)
            )
            .onAppear { animate = true }
    }
}

struct OnThisWeekRow: View {
    var days: [DayCardVM]
    var onTap: (DayCardVM) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(days) { d in
                    Button { onTap(d) } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 20).fill(Color.ssCard)
                            CollageView(thumbs: d.thumbs)
                                .clipShape(RoundedRectangle(cornerRadius: 20))
                            RoundedRectangle(cornerRadius: 20).stroke(Color.ssStroke, lineWidth: 1)
                        }
                        .frame(width: 200, height: 160)
                        .overlay(
                            VStack {
                                Spacer()
                                HStack {
                                    Text(d.title).foregroundColor(.ssText).font(.headline)
                                    Spacer()
                                    Text(d.count > 0 ? "\(d.count)" : "–")
                                        .foregroundColor(.ssSubt).font(.subheadline)
                                }
                                .padding(10)
                            }
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
    }
}

struct MonthTileRow: View {
    var months: [MonthCardVM]
    var onTap: (Int) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(months) { m in
                    Button { onTap(m.month) } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 20).fill(Color.ssCard)
                            CollageView(thumbs: m.thumbs)
                                .clipShape(RoundedRectangle(cornerRadius: 20))
                            RoundedRectangle(cornerRadius: 20).stroke(Color.ssStroke, lineWidth: 1)
                        }
                        .frame(width: 230, height: 260)
                        .overlay(
                            VStack {
                                Spacer()
                                HStack {
                                    Text(shortName(for: m.month))
                                        .foregroundColor(.ssText).font(.title3.bold())
                                    Spacer()
                                    Text(m.count > 0 ? "\(m.count)" : "–")
                                        .foregroundColor(.ssSubt).font(.subheadline)
                                }.padding(12)
                            }
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
    }

    private func shortName(for month: Int) -> String {
        let names = ["janv.","févr.","mars","avr.","mai","juin","juil.","août","sept.","oct.","nov.","déc."]
        return names[max(1, min(12, month)) - 1]
    }
}

struct CollageView: View {
    var thumbs: [UIImage]
    var body: some View {
        ZStack {
            if thumbs.isEmpty {
                Color.ssCard.opacity(0.3)
            } else if thumbs.count == 1 {
                Image(uiImage: thumbs[0]).resizable().scaledToFill()
            } else if thumbs.count == 2 {
                HStack(spacing: 2) {
                    Image(uiImage: thumbs[0]).resizable().scaledToFill()
                    Image(uiImage: thumbs[1]).resizable().scaledToFill()
                }
            } else {
                GeometryReader { g in
                    let w = g.size.width, h = g.size.height
                    Image(uiImage: thumbs[0]).resizable().scaledToFill()
                        .frame(width: w*0.5-1, height: h*0.5-1).clipped()
                        .position(x: w*0.25, y: h*0.25)
                    Image(uiImage: thumbs[1]).resizable().scaledToFill()
                        .frame(width: w*0.5-1, height: h*0.5-1).clipped()
                        .position(x: w*0.75, y: h*0.25)
                    Image(uiImage: thumbs[2]).resizable().scaledToFill()
                        .frame(width: w-2, height: h*0.5-1).clipped()
                        .position(x: w*0.5, y: h*0.75)
                }
            }
        }
    }
}

struct UtilitiesRow: View {
    let actions: [(String, String)]
    let previews: [String:[UIImage]]
    var onTap: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(actions, id: \.0) { item in
                    Button { onTap(item.0) } label: {
                        VStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16).fill(Color.ssCard)
                                CollageView(thumbs: previews[item.0] ?? [])
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                RoundedRectangle(cornerRadius: 16).stroke(Color.ssStroke, lineWidth: 1)
                                Image(systemName: item.1)
                                    .font(.title2).foregroundColor(.ssText)
                                    .shadow(radius: 6).opacity((previews[item.0] ?? []).isEmpty ? 1 : 0)
                            }
                            .frame(width: 120, height: 120)

                            Text(item.0).foregroundColor(.ssText).font(.subheadline)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 24).fill(Color.ssCard))
                        .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.ssStroke, lineWidth: 1))
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
    }
}

struct SectionHeader: View {
    let title: String
    init(_ t: String){ title = t }
    var body: some View {
        Text(title).font(.system(size: 20, weight: .semibold, design: .rounded))
            .foregroundColor(.ssText).opacity(0.9)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Session Sheet
struct SessionSheet: View {
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var library: PhotoLibrary
    @EnvironmentObject var session: SessionVM

    @State private var scope: SessionScope = .all
    @State private var selectedYear: Int = Calendar.current.component(.year, from: Date())
    @State private var selectedMonth: Int = Calendar.current.component(.month, from: Date())
    @State private var filters = SessionFilters()
    @State private var sessionSize: Double = 100
    @State private var detectDuplicates = true

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Capsule().fill(Color.ssStroke).frame(width: 44, height: 6)
                .frame(maxWidth: .infinity).padding(.top, 8)

            Text("Session rapide").font(.title2.bold()).foregroundColor(.ssText)

            Text("Portée").font(.headline).foregroundColor(.ssText)
            ScopeChips(scope: $scope, selectedYear: $selectedYear, selectedMonth: $selectedMonth)

            Text("Filtres").font(.headline).foregroundColor(.ssText)
            FilterChips(filters: $filters)

            VStack(alignment: .leading) {
                Text("Taille de session : \(Int(sessionSize))").foregroundColor(.ssText)
                Slider(value: $sessionSize, in: 10...500, step: 10).tint(.ssText)
            }

            Toggle(isOn: $detectDuplicates) {
                Text("Détection des doublons (ML)").foregroundColor(.ssText)
            }.toggleStyle(SwitchToggleStyle(tint: .ssText))

            Spacer()
            Button {
                let assets = library.fetchAssets(scope: scope, year: selectedYear, month: selectedMonth, filters: filters, limit: Int(sessionSize))
                session.duplicateDetectionEnabled = detectDuplicates
                session.reset(with: assets, library: library)
                router.showSessionSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { router.showTri = true }
            } label: {
                Text("Lancer").font(.headline).foregroundColor(.ssBG)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color.ssText))
            }
        }
        .padding(16)
        .background(Color.ssBG)
    }
}

struct ScopeChips: View {
    @Binding var scope: SessionScope
    @Binding var selectedYear: Int
    @Binding var selectedMonth: Int

    var years: [Int] {
        let now = Calendar.current.component(.year, from: Date())
        return Array((2007...now).reversed())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Chip("Tout", active: scope == .all) { scope = .all }
                Chip("Année", active: scope == .year) { scope = .year }
                Chip("Mois (toutes années)", active: scope == .month) { scope = .month }
            }
            if scope == .year {
                Picker("Année", selection: $selectedYear) {
                    ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                }.pickerStyle(.wheel).frame(height: 120).clipped()
            }
            if scope == .month {
                Picker("Mois", selection: $selectedMonth) {
                    ForEach(1...12, id: \.self) { Text(Calendar.current.monthSymbols[$0-1]).tag($0) }
                }.pickerStyle(.wheel).frame(height: 120).clipped()
            }
        }
    }
}

struct FilterChips: View {
    @Binding var filters: SessionFilters
    var body: some View {
        ChipsGrid {
            Chip("Photos",    active: filters.photos)      { filters.photos.toggle() }
            Chip("Vidéos",    active: filters.videos)      { filters.videos.toggle() }
            Chip("Live",      active: filters.live)        { filters.live.toggle() }
            Chip("Captures",  active: filters.screenshots) { filters.screenshots.toggle() }
            Chip("Rafales",   active: filters.bursts)      { filters.bursts.toggle() }
            Chip("Doublons",  active: filters.duplicates)  { filters.duplicates.toggle() }
        }
    }
}

struct ChipsGrid<Content: View>: View {
    private let columns = [GridItem(.adaptive(minimum: 110), alignment: .leading)]
    @ViewBuilder var content: () -> Content
    var body: some View { LazyVGrid(columns: columns, spacing: 8) { content() } }
}

struct Chip: View {
    let title: String; var active = false; var action: () -> Void
    init(_ t: String, active: Bool = false, action: @escaping () -> Void) {
        self.title = t; self.active = active; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundColor(active ? .ssBG : .ssText)
                .padding(.vertical, 10).padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 14).fill(active ? Color.ssText : .clear))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.ssText, lineWidth: active ? 0 : 1.5))
        }
        .buttonStyle(.plain)
    }
}
// MARK: - Tri (UI + gestes + bouton Comparer branché sur l'INDEX GLOBAL)
private let cardCorner: CGFloat = 28
private let cardInset: CGFloat = 8
private func cardMask() -> RoundedRectangle { RoundedRectangle(cornerRadius: cardCorner, style: .continuous) }

struct TriSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var session: SessionVM
    @EnvironmentObject var library: PhotoLibrary

    @State private var showCompare = false
    @State private var offset: CGSize = .zero
    @State private var blockGestures = false
    @State private var compareIDs: [String] = []

    @State private var flyingThumb: UIImage? = nil
    @State private var flyOffset: CGSize = .zero
    @State private var flyRotation: Double = 0
    @State private var isFlying = false

    @State private var dragTease: CGFloat = 0 // 0..1

    @Namespace private var cardNS
    @State private var isPromoting: Bool = false
    @State private var promotingItemID: String? = nil
    @State private var promotingThumb: UIImage? = nil

    @State private var didHitRight = false
    @State private var didHitLeft  = false
    @State private var didHitUp    = false

    @State private var pauseTick = 0

    private let H: CGFloat = 90   // seuil horizontal
    private let U: CGFloat = -90  // seuil vertical (haut)

    @State private var failedCount: Int = 0
    @State private var isLoading: Bool = false
    @State private var isThumbsDragging: Bool = false
    @State private var containerCenterX: CGFloat = 0
    @State private var isProgrammaticScroll: Bool = false
    @State private var snapWork: DispatchWorkItem? = nil

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.ssBG.ignoresSafeArea()

            VStack(spacing: 12) {
                headerBar
                progressArea.padding(.horizontal, 16)
                cardsStack
                compareButton.padding(.top, 8)
                DeleteBar(marked: session.marked) { session.commitDeletes() }
                    .padding(.horizontal, 16)
            }

            undoOverlay
            endOverlay
        }
        .navigationBarBackButtonHidden(true)
        .fullScreenCover(isPresented: $showCompare) {
            CompareView(groupIDs: compareIDs, allItems: session.items)
                .environmentObject(library)
                .environmentObject(session)
        }
        .onDisappear {
            NotificationCenter.default.post(name: .triStopPlayback, object: nil)
            VideoPreloader.shared.clear()
        }
    }

    private var headerBar: some View {
        HStack {
            Button(action: { dismiss() }) {
                Image(systemName: "chevron.left")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.ssText)
            }
            Spacer()
            Text("Session en cours").font(.headline).foregroundColor(.ssText)
            Spacer(); Spacer().frame(width: 28)
        }
        .padding(.horizontal, 16).padding(.top, 4)
    }

    private var progressArea: some View {
        ProgressHeader(
            progress: session.progress,
            treated: session.processed,
            left: session.remaining,
            marked: session.marked,
            freedText: session.pendingFreedBytesText
        )
    }

    private var cardsStack: some View {
        GeometryReader { geo in
            let innerW = geo.size.width - 32

            ZStack {
                // 0) Troisième (i+2) — très sombre
                if let third = session.items[safe: session.currentIndex + 2],
                   let thirdThumb = third.thumbnail {
                    ZStack { Color.clear }
                        .frame(width: innerW)
                        .overlay(
                            RoundedRectangle(cornerRadius: cardCorner, style: .continuous)
                                .stroke(Color.clear, lineWidth: 0)
                                .padding(cardInset)
                        )
                        .offset(y: -96 + 24 * dragTease)
                        .overlay(
                            Image(uiImage: thirdThumb)
                                .resizable().scaledToFit()
                                .overlay(Rectangle().fill(Color.black.opacity(0.88)))
                                .padding(cardInset)
                        )
                        .clipShape(cardMask())
                        .allowsHitTesting(false)
                        .zIndex(-1)
                }

                // 1) Suivante (i+1) — sombre
                if let next = session.items[safe: session.currentIndex + 1],
                   let nextThumb = next.thumbnail {
                     let yBase: CGFloat = -52 + 52 * dragTease
                     let y: CGFloat = isPromoting ? 0 : yBase
                     let dimming = max(0.0, min(0.78, 0.78 - Double(dragTease) * 0.78))

                     ZStack { Color.clear }
                         .frame(width: innerW)
                         .overlay(
                             RoundedRectangle(cornerRadius: cardCorner, style: .continuous)
                                 .stroke(Color.clear, lineWidth: 0)
                                 .padding(cardInset)
                         )
                         .offset(y: y)
                         .overlay(
                             Image(uiImage: nextThumb)
                                 .resizable().scaledToFit()
                                 .overlay(Rectangle().fill(Color.black.opacity(dimming)))
                                 .padding(cardInset)
                         )
                         .clipShape(cardMask())
                         .matchedGeometryEffect(
                             id: next.id, in: cardNS, properties: .frame, anchor: .center, isSource: true
                         )
                         .allowsHitTesting(false)
                         .animation(.linear(duration: 0.12), value: dragTease)
                         .animation(nil, value: isPromoting)
                         .zIndex(0)
                }

                // 1.5) Carte promue
                if isPromoting, let pid = promotingItemID, let pthumb = promotingThumb {
                    ZStack { Color.clear }
                        .frame(width: innerW)
                        .overlay(
                            RoundedRectangle(cornerRadius: cardCorner, style: .continuous)
                                .stroke(Color.clear, lineWidth: 0)
                                .padding(cardInset)
                        )
                        .overlay(Image(uiImage: pthumb).resizable().scaledToFit().padding(cardInset))
                        .clipShape(cardMask())
                        .matchedGeometryEffect(
                            id: pid, in: cardNS, properties: .frame, anchor: .center, isSource: false
                        )
                        .allowsHitTesting(false)
                        .zIndex(0.5)
                }

                // 2) Carte active
                if session.currentIndex < session.items.count {
                    MediaRendererView(
                        item: session.items[session.currentIndex],
                        blockGestures: $blockGestures,
                        pauseSignal: pauseTick
                    )
                    .frame(width: innerW)
                    .padding(cardInset)
                    .clipShape(cardMask())
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 6)
                    .opacity(isFlying ? 0 : 1)
                    .offset(offset)
                    .rotationEffect(.degrees(Double(offset.width / geo.size.width) * 8))
                    .scaleEffect(1 - min(0.04, abs(offset.width) / geo.size.width * 0.04))
                    .animation(.interactiveSpring(response: 0.35, dampingFraction: 0.85), value: offset)
                    .contentShape(Rectangle())
                    .gesture(dragGesture(geo: geo))
                    .zIndex(1)
                }

                // 3) Thumb qui s'envole
                if let thumb = flyingThumb {
                    Image(uiImage: thumb)
                        .resizable().scaledToFit()
                        .frame(width: innerW)
                        .overlay(
                            RoundedRectangle(cornerRadius: cardCorner, style: .continuous)
                                .stroke(Color.clear, lineWidth: 0)
                                .padding(cardInset)
                        )
                        .clipShape(cardMask())
                        .offset(flyOffset)
                        .rotationEffect(.degrees(flyRotation))
                        .allowsHitTesting(false)
                        .zIndex(2)
                }

                // 4) Labels feedback
                VStack {
                    HStack {
                        Text("GARDER")
                            .font(.headline.bold()).foregroundColor(.ssKeep)
                            .opacity(max(0, min(1, Double((offset.width)/120))))
                        Spacer()
                        Text("SUPPRIMER")
                            .font(.headline.bold()).foregroundColor(.ssDelete)
                            .opacity(max(0, min(1, Double((-offset.width)/120))))
                    }
                    .padding(24)
                    Spacer()
                    Text("FAVORI ↑")
                        .font(.headline.bold()).foregroundColor(.ssFav)
                        .opacity(max(0, min(1, Double((-offset.height)/140))))
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, 32)
            }
        }
        .frame(maxHeight: .infinity)
        .onAppear { preloadNeighbors() }
        .onChange(of: session.currentIndex) { _, _ in
            resetHaptics()
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { dragTease = 0 }
            preloadNeighbors()
        }
    }

    private var compareButton: some View {
        let current = session.items[safe: session.currentIndex]
        let twins: [String] = {
            guard let c = current, c.asset.mediaType == .image else { return [] }
            let g = library.globalDuplicateMap[c.id] ?? []
            let s = session.sessionDuplicateMap[c.id] ?? []
            return !g.isEmpty ? g : s
        }()
        return Button {
            guard let c = current else { return }
            compareIDs = [c.id] + twins
            showCompare = true
        } label: {
            Text(twins.isEmpty ? "Comparer" : "Comparer → (doublons: \(twins.count))")
                .font(.subheadline.bold()).foregroundColor(.ssText.opacity(twins.isEmpty ? 0 : 1))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(twins.isEmpty ? Color.clear : Color.ssText, lineWidth: 1))
        }
        .disabled(twins.isEmpty)
        .frame(height: 44)
    }

    private var undoOverlay: some View {
        HStack {
            Button { session.undo() } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.ssText)
                    .padding(14)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.leading, 20)
            Spacer()
        }
        .padding(.bottom, 94)
    }

    private var endOverlay: some View {
        Group {
            if session.items.isEmpty {
                EndSessionOverlay(
                    processed: session.processed,
                    remaining: session.remaining,
                    marked: session.marked,
                    estimatedText: session.pendingFreedBytesText,
                    onDeleteNow: {
                        session.commitDeletes()
                        dismiss()
                    },
                    onBackHome: { dismiss() }
                )
                .transition(.opacity)
            }
        }
    }

    // MARK: Gestes & Anim
    private func dragGesture(geo: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { v in
                guard !blockGestures, !isFlying else { return }
                offset = v.translation

                let widthForFullTease = max(60, (geo.size.width - 32) * 0.6)
                dragTease = min(1, abs(offset.width) / widthForFullTease)

                if offset.width > H, !didHitRight { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); didHitRight = true }
                if offset.width < -H, !didHitLeft  { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); didHitLeft  = true }
                if offset.height < U, !didHitUp    { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); didHitUp    = true }
            }
            .onEnded { v in
                guard !blockGestures, !isFlying else {
                    withAnimation(.spring()) { offset = .zero; dragTease = 0 }
                    return
                }
                let x = v.translation.width
                let y = v.translation.height

                if y < U      { flyAndCommit(direction: .up) }
                else if x > H { flyAndCommit(direction: .right) }
                else if x < -H { flyAndCommit(direction: .left) }
                else {
                    withAnimation(.spring()) { offset = .zero; dragTease = 0 }
                }
            }
    }

    private enum FlyDir { case left, right, up }

    private func performSessionAction(for direction: FlyDir) {
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            switch direction {
            case .left:  session.deleteMark()
            case .right: session.keep()
            case .up:    session.favoriteToggle()
            }
        }
    }

    private func flyAndCommit(direction: FlyDir) {
        pauseTick &+= 1
        NotificationCenter.default.post(name: .triStopPlayback, object: nil)

        let thumb = session.items[safe: session.currentIndex]?.thumbnail
        flyingThumb = thumb
        isFlying = true
        flyOffset = offset
        flyRotation = Double(offset.width / 320) * 10

        if let next = session.items[safe: session.currentIndex + 1],
           let nextThumb = next.thumbnail {
            promotingItemID = next.id
            promotingThumb  = nextThumb
            withAnimation(.easeOut(duration: 0.24)) { isPromoting = true }
        }

        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { offset = .zero }

        var end = flyOffset
        switch direction {
        case .left:  end.width = -900
        case .right: end.width =  900
        case .up:    end.height = -900
        }

        withAnimation(.easeIn(duration: 0.26)) {
            flyOffset = end
            flyRotation += direction == .up ? 0 : (direction == .left ? -12 : 12)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { performSessionAction(for: direction) }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
            flyingThumb = nil
            flyOffset = .zero
            flyRotation = 0
            isFlying = false

            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                isPromoting = false
                promotingItemID = nil
                promotingThumb  = nil
                dragTease = 0
            }
            preloadNeighbors()
            resetHaptics()
        }
    }

    private func resetHaptics() { didHitLeft = false; didHitRight = false; didHitUp = false }

    private func preloadNeighbors() {
        guard !session.items.isEmpty else { return }
        let i = session.currentIndex
        if i + 1 < session.items.count { VideoPreloader.shared.preload(session.items[i + 1].asset) }
        if i + 2 < session.items.count { VideoPreloader.shared.preload(session.items[i + 2].asset) }
        if i + 3 < session.items.count { VideoPreloader.shared.preload(session.items[i + 3].asset) }
        if i - 1 >= 0               { VideoPreloader.shared.preload(session.items[i - 1].asset) }
    }
}

// MARK: - DeleteBar
struct DeleteBar: View {
    var marked: Int
    var onCommit: () -> Void
    var body: some View {
        Button(action: onCommit) {
            HStack {
                Image(systemName: "trash")
                Text(marked > 0 ? "Supprimer marquées (\(marked))" : "Supprimer marquées")
                    .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .fill(marked > 0 ? Color.ssDelete : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(marked > 0 ? Color.clear : Color.ssText, lineWidth: 1)
            )
            .foregroundColor(marked > 0 ? .ssBG : .ssText)
        }
        .disabled(marked == 0)
    }
}

// MARK: - En-tête de progression
struct ProgressHeader: View {
    var progress: Double
    var treated: Int
    var left: Int
    var marked: Int
    var freedText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("≈ \(freedText) à libérer")
                    .font(.headline)
                    .foregroundColor(.ssText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.ssCard)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.ssStroke, lineWidth: 1))
                    )
                Spacer()
            }

            ZStack(alignment: .leading) {
                Capsule().fill(Color.gray.opacity(0.35)).frame(height: 8)
                GeometryReader { g in
                    Capsule()
                        .fill(Color.ssText)
                        .frame(width: max(0, min(1, progress)) * g.size.width, height: 8)
                }
            }
            .frame(height: 8)

            HStack {
                Label("Traité \(treated)", systemImage: "checkmark.circle")
                Spacer()
                Label("Restant \(left)", systemImage: "clock")
                Spacer()
                Label("Marquées \(marked)", systemImage: "trash")
            }
            .font(.footnote)
            .foregroundColor(.ssSubt)
        }
    }
}

// MARK: - Mini widget
struct MiniStatsRow: View {
    @AppStorage("ss_streakDays") private var streakDays: Int = 0
    @AppStorage("ss_totalFreedBytes") private var totalFreedBytes: Int = 0

    var body: some View {
        HStack(spacing: 10) {
            Text("🔥 Streak \(streakDays) jours")
            Text("🧹 \(formatBytes(totalFreedBytes)) libérés")
        }
        .font(.footnote.weight(.semibold))
        .foregroundColor(.ssText)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.ssCard)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.ssStroke, lineWidth: 1))
        )
    }
}

// MARK: - Overlay fin de session
struct EndSessionOverlay: View {
    var processed: Int
    var remaining: Int
    var marked: Int
    var estimatedText: String
    var onDeleteNow: () -> Void
    var onBackHome: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()

            VStack(spacing: 18) {
                Text("🎉 Session terminée")
                    .font(.title.weight(.bold))
                    .foregroundColor(.ssText)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Traités : \(processed)")
                    Text("Restants : \(remaining)")
                    Text("Marqués : \(marked) • \(estimatedText)")
                }
                .foregroundColor(.ssText)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color.ssCard)
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.ssStroke, lineWidth: 1))
                )
                .padding(.horizontal, 16)

                Button(action: onDeleteNow) {
                    Text("Supprimer maintenant (\(marked))")
                        .font(.headline)
                        .foregroundColor(.ssBG)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 18).fill(Color.ssDelete))
                }
                .padding(.horizontal, 16)

                Button(action: onBackHome) {
                    Text("Retour à l'accueil")
                        .font(.headline)
                        .foregroundColor(.ssText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.ssText, lineWidth: 1))
                }
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, 10)
        }
    }
}

// MARK: - Comparer (utilise l'index global pour charger les thumbs manquantes)
struct CompareView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var library: PhotoLibrary
    @EnvironmentObject var session: SessionVM

    let groupIDs: [String]
    let allItems: [MediaItem]

    @State private var images: [UIImage] = []
    @State private var selectedIndex: Int = 0
    @State private var viewMode: Int = 0 // 0 = Défilement, 1 = Grille
    @State private var failedCount: Int = 0
    @State private var isLoading: Bool = false
    @State private var ids: [String] = []
    @State private var decisions: [String: Int] = [:] // 1 = keep (vert), -1 = delete (rouge)

    var body: some View {
        ZStack {
            Color.ssBG.ignoresSafeArea()
            VStack {
                HStack {
                    Button(action: { dismiss() }) {
                        Image(systemName: "xmark")
                            .font(.title2.weight(.bold))
                            .foregroundColor(.ssText)
                    }
                    Spacer()
                    Text("Comparer — Doublons (\(max(ids.count - 1, 0)))")
                        .foregroundColor(.ssText)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.top, 6)

                Picker("Mode", selection: $viewMode) {
                    Text("Défilement").tag(0)
                    Text("Grille").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 6)

                if failedCount > 0 {
                    HStack(spacing: 10) {
                        Text("\(failedCount) éléments introuvables (accès limité ou non téléchargés iCloud)")
                            .font(.footnote)
                            .foregroundColor(.ssSubt)
                        Spacer()
                        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
                            Button("Choisir plus…") { library.presentLimitedPicker() }
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, 16)
                }

                Group {
                    if isLoading {
                        VStack(spacing: 12) { ProgressView(); Text("Chargement…").foregroundColor(.ssSubt).font(.footnote) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if images.isEmpty {
                        VStack(spacing: 10) {
                            Text("Aucun aperçu disponible").foregroundColor(.ssText).font(.headline)
                            Text("Causes possibles : accès limité, originaux iCloud non téléchargés, ou éléments supprimés.")
                                .foregroundColor(.ssSubt).font(.footnote).multilineTextAlignment(.center).padding(.horizontal, 24)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if viewMode == 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .topTrailing) {
                                TabView(selection: $selectedIndex) {
                                    ForEach(Array(images.enumerated()), id: \.offset) { idx, img in
                                        ZStack(alignment: .topLeading) {
                                            Image(uiImage: img)
                                                .resizable().scaledToFit()
                                                .frame(width: geo.size.width)
                                                .tag(idx)
                                            // Pastille sur l'image pleine
                                            if let id = ids[safe: idx] {
                                                badgeView(for: id)
                                                    .padding(10)
                                            }
                                        }
                                    }
                                }
                                .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))

                                // Compteur
                                if !images.isEmpty {
                                    Text("\(min(selectedIndex + 1, images.count))/\(images.count)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.ssText)
                                        .padding(8)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .padding(.top, 8)
                                        .padding(.trailing, 16)
                                }
                            }
                        }
                    } else {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12) {
                                ForEach(Array(images.enumerated()), id: \.offset) { idx, img in
                                    Button { selectedIndex = idx; withAnimation { viewMode = 0 } } label: {
                                        ZStack(alignment: .topLeading) {
                                            Image(uiImage: img)
                                                .resizable().scaledToFill()
                                                .frame(width: 120, height: 120)
                                                .clipped().cornerRadius(12)
                                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.ssStroke, lineWidth: 1))
                                            if let id = ids[safe: idx] { badgeView(for: id).padding(6) }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(16)
                        }
                    }
                }

                // Vignettes fixes centrées
                if viewMode == 0 && images.count > 1 {
                    let thumb: CGFloat = 32
                    let spacing: CGFloat = 6
                    HStack { Spacer()
                        HStack(spacing: spacing) {
                            ForEach(Array(images.enumerated()), id: \.offset) { idx, img in
                                Button { withAnimation { selectedIndex = idx } } label: {
                                    ZStack(alignment: .topLeading) {
                                        Image(uiImage: img)
                                            .resizable().scaledToFill()
                                            .frame(width: thumb, height: thumb)
                                            .clipped().cornerRadius(6)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6)
                                                    .stroke(idx == selectedIndex ? Color.ssText : Color.ssStroke, lineWidth: idx == selectedIndex ? 2 : 1)
                                            )
                                        if let id = ids[safe: idx] { badgeView(for: id).padding(3) }
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                    Spacer() }
                    .padding(.bottom, 6)
                }

                // Barre d'actions
                let toDeleteCount = ids.filter { decisions[$0] == -1 }.count
                HStack(spacing: 10) {
                    ActionOutline("✅  Garder")  { toggleDecision(+1) }
                    ActionOutline("🗑️  Jeter")   { toggleDecision(-1) }
                    Spacer()
                    Text("\(toDeleteCount) à supprimer")
                        .font(.footnote.weight(.semibold)).foregroundColor(.ssSubt)
                    ActionOutline("Terminer") { finishAndApplyDeletes() }
                    ActionOutline("Fermer")  { dismiss() }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
        }
        .onAppear {
            if ids.isEmpty { ids = groupIDs }
            Task { await loadImages() }
        }
    }

    // Pastille (badge) en haut à gauche
    @ViewBuilder private func badgeView(for id: String) -> some View {
        if let d = decisions[id] {
            let color: Color = (d == -1) ? .ssDelete : .ssKeep
            Text(d == -1 ? "Jeter" : "Garder")
                .font(.caption2.weight(.bold))
                .foregroundColor(.ssBG)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 8).fill(color))
        } else { EmptyView() }
    }

    private func toggleDecision(_ val: Int) {
        guard selectedIndex < ids.count else { return }
        let id = ids[selectedIndex]
        if decisions[id] == val { decisions[id] = nil } else { decisions[id] = val }
    }

    private func finishAndApplyDeletes() {
        let idsToDelete = ids.filter { decisions[$0] == -1 }
        guard !idsToDelete.isEmpty else { dismiss(); return }
        var assets: [PHAsset] = []
        for id in idsToDelete {
            if let a = fetchAsset(by: id) { assets.append(a) }
        }
        session.markPendingDelete(assets: assets)
        dismiss()
    }

    private func findItem(id: String) -> MediaItem? {
        allItems.first(where: { $0.id == id })
    }

    private func fetchAsset(by id: String) -> PHAsset? {
        let res = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        return res.firstObject
    }

    private func loadThumbSync(for asset: PHAsset, target: CGSize) -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isSynchronous = true
        opts.isNetworkAccessAllowed = true

        var img: UIImage?
        library.manager.requestImage(for: asset,
                                     targetSize: target,
                                     contentMode: .aspectFit,
                                     options: opts) { ui, _ in img = ui }
        return img
    }

    private func loadThumbFallback(for asset: PHAsset, target: CGSize) -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .fastFormat
        opts.resizeMode = .fast
        opts.isSynchronous = true
        opts.isNetworkAccessAllowed = true
        var img: UIImage?
        library.manager.requestImage(for: asset,
                                     targetSize: target,
                                     contentMode: .aspectFill,
                                     options: opts) { ui, _ in img = ui }
        return img
    }

    private func requestImageAsync(for asset: PHAsset, target: CGSize, completion: @escaping (UIImage?) -> Void) {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isSynchronous = false
        opts.isNetworkAccessAllowed = true
        library.manager.requestImage(
            for: asset,
            targetSize: target,
            contentMode: .aspectFit,
            options: opts
        ) { ui, _ in
            if let ui { completion(ui); return }
            // Fallback to full data request (may download from iCloud)
            let dataOpts = PHImageRequestOptions()
            dataOpts.deliveryMode = .highQualityFormat
            dataOpts.isSynchronous = false
            dataOpts.isNetworkAccessAllowed = true
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: dataOpts) { data, _, _, _ in
                if let data, let img = UIImage(data: data) { completion(img) } else { completion(nil) }
            }
        }
    }

    private func loadImages() async {
        // Request images close to screen pixel width to avoid blur in pager
        let scale = UIScreen.main.scale
        let screenW = UIScreen.main.bounds.width
        let longSidePx = min(2400, Int(screenW * scale * 1.4))
        let target = CGSize(width: longSidePx, height: longSidePx)
        DispatchQueue.main.async { self.isLoading = true }
        await withCheckedContinuation { cont in
            let group = DispatchGroup()
            var results: [UIImage?] = Array(repeating: nil, count: ids.count)
            var misses = 0
            for (idx, id) in ids.enumerated() {
                group.enter()
                let inSessionThumb = findItem(id: id)?.thumbnail
                if let asset = fetchAsset(by: id) {
                    requestImageAsync(for: asset, target: target) { img in
                        if let img {
                            results[idx] = img
                        } else if let lo = self.loadThumbFallback(for: asset, target: CGSize(width: 800, height: 800)) {
                            results[idx] = lo
                        } else if let t = inSessionThumb {
                            results[idx] = t
                        } else {
                            misses &+= 1
                        }
                        group.leave()
                    }
                } else {
                    if let t = inSessionThumb { results[idx] = t } else { misses &+= 1 }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                self.images = results.compactMap { $0 }
                self.selectedIndex = 0
                self.failedCount = misses
                self.isLoading = false
                cont.resume()
            }
        }
    }

    // MARK: Actions (gardez/jetez sans fermer la vue)
    private func actKeep() {
        guard !ids.isEmpty, selectedIndex < ids.count else { return }
        let id = ids[selectedIndex]
        session.keep(id: id)
        removeCurrent()
    }
    private func actDelete() {
        guard !ids.isEmpty, selectedIndex < ids.count else { return }
        let id = ids[selectedIndex]
        session.deleteMark(id: id)
        removeCurrent()
    }
    private func removeCurrent() {
        if selectedIndex < images.count { images.remove(at: selectedIndex) }
        if selectedIndex < ids.count { ids.remove(at: selectedIndex) }
        if images.isEmpty || ids.isEmpty { dismiss(); return }
        if selectedIndex >= images.count { selectedIndex = max(0, images.count - 1) }
    }
}

struct Filmstrip: View {
    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<5) { _ in
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.ssStroke, lineWidth: 1.2)
                    .frame(width: 120, height: 120)
            }
        }.padding(.vertical, 12)
    }
}

struct ActionOutline: View {
    let title: String; var action: () -> Void
    init(_ t: String, action: @escaping () -> Void) { self.title = t; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.subheadline.bold()).foregroundColor(.ssText)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.ssText, lineWidth: 1))
        }
    }
}

// MARK: - Video preloader (LRU + peek + prewarm)
final class VideoPreloader {
    static let shared = VideoPreloader()
    private init() {}

    private let manager = PHCachingImageManager()
    private let queue   = DispatchQueue(label: "video.preloader", qos: .userInitiated)

    private var cache: [String: AVPlayerItem] = [:]
    private var order: [String] = []
    private let lock = NSLock()
    private let capacity = 6

    private func touch(_ key: String) {
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }

    private func evictIfNeeded() {
        while order.count > capacity {
            let oldKey = order.removeFirst()
            cache[oldKey] = nil
        }
    }

    func preload(_ asset: PHAsset) {
        guard asset.mediaType == .video else { return }
        let key = asset.localIdentifier

        lock.lock()
        if cache[key] != nil { lock.unlock(); return }
        lock.unlock()

        let opts = PHVideoRequestOptions()
        opts.deliveryMode = .automatic
        opts.isNetworkAccessAllowed = true

        queue.async {
            self.manager.requestPlayerItem(forVideo: asset, options: opts) { item, _ in
                guard let item else { return }
                self.lock.lock()
                self.cache[key] = item
                self.touch(key)
                self.evictIfNeeded()
                self.lock.unlock()
            }
        }
    }

    func peek(_ asset: PHAsset) -> AVPlayerItem? {
        let key = asset.localIdentifier
        lock.lock(); defer { lock.unlock() }
        if let it = cache[key] {
            touch(key)
            return it
        }
        return nil
    }

    func take(_ asset: PHAsset) -> AVPlayerItem? {
        let key = asset.localIdentifier
        lock.lock(); defer { lock.unlock() }
        let it = cache[key]
        cache[key] = nil
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        return it
    }

    func clear() {
        lock.lock()
        cache.removeAll()
        order.removeAll()
        lock.unlock()
    }
}

// MARK: - Video layer host (SwiftUI)
struct VideoLayer: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> UIView {
        let v = PlayerView()
        v.playerLayer.videoGravity = .resizeAspect
        v.player = player
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? PlayerView)?.player = player
    }
    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var player: AVPlayer? {
            get { playerLayer.player }
            set { playerLayer.player = newValue }
        }
    }
}

// MARK: - UISlider bridge pour scrubbing
struct SeekSlider: UIViewRepresentable {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var onTouchDown: () -> Void = {}
    var onTouchUp: () -> Void = {}
    var onChange: (Double) -> Void = { _ in }

    func makeUIView(context: Context) -> UISlider {
        let s = UISlider()
        s.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        s.addTarget(context.coordinator, action: #selector(Coordinator.touchDown), for: .touchDown)
        s.addTarget(context.coordinator, action: #selector(Coordinator.touchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return s
    }
    func updateUIView(_ ui: UISlider, context: Context) {
        ui.minimumValue = Float(range.lowerBound)
        ui.maximumValue = Float(range.upperBound)
        if ui.value != Float(value) { ui.value = Float(value) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        let parent: SeekSlider
        init(_ p: SeekSlider) { parent = p }
        @objc func changed(_ s: UISlider) { parent.value = Double(s.value); parent.onChange(Double(s.value)) }
        @objc func touchDown() { parent.onTouchDown() }
        @objc func touchUp()   { parent.onTouchUp() }
    }
}

// MARK: - Barres de contrôle vidéo
struct VideoControlsBar: View {
    @Binding var isPlaying: Bool
    @Binding var progress: Double
    let duration: Double
    @Binding var isMuted: Bool
    var onPlayPause: () -> Void
    var onScrubStart: () -> Void
    var onScrubChange: (Double) -> Void
    var onScrubEnd: () -> Void
    var onToggleMute: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.title3.weight(.bold))
            }
            SeekSlider(
                value: $progress,
                range: 0...max(0.1, duration),
                onTouchDown: onScrubStart,
                onTouchUp: onScrubEnd,
                onChange: onScrubChange
            )
            .frame(height: 28)

            Button(action: onToggleMute) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.title3.weight(.bold))
            }
        }
        .foregroundColor(.ssText)
        .padding(10)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

// MARK: - Live Photo wrapper
struct LivePhotoContainer: UIViewRepresentable {
    let asset: PHAsset

    func makeUIView(context: Context) -> PHLivePhotoView {
        let v = PHLivePhotoView()
        v.contentMode = .scaleAspectFit
        v.startPlayback(with: .hint)
        return v
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        let opts = PHLivePhotoRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        let target = CGSize(width: 1920, height: 1920)

        PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: target,
            contentMode: .aspectFit,
            options: opts
        ) { lp, _ in
            if let lp = lp {
                view.livePhoto = lp
                view.startPlayback(with: .hint)
            }
        }
    }
}

// MARK: - Rendu média (photo / live / vidéo loop)
struct MediaRendererView: View {
    let item: MediaItem
    @Binding var blockGestures: Bool
    let pauseSignal: Int

    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    @State private var duration: Double = 0
    @State private var current: Double = 0
    @State private var isPlaying = false
    @State private var isMuted = false
    @State private var timeObserver: Any?
    @State private var isLoading = false
    @State private var showCover = true
    @State private var readyObserver: NSKeyValueObservation?

    var body: some View {
        ZStack(alignment: .bottom) {
            content

            if isLoading { ProgressView().padding(.bottom, 60) }

            if item.asset.mediaType == .video {
                VideoControlsBar(
                    isPlaying: $isPlaying,
                    progress: $current,
                    duration: duration,
                    isMuted: $isMuted,
                    onPlayPause: togglePlay,
                    onScrubStart: { blockGestures = true },
                    onScrubChange: { seek(to: $0) },
                    onScrubEnd: { blockGestures = false },
                    onToggleMute: toggleMute
                )
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: item.id) { await loadIfNeeded() }
        .onDisappear { cleanup() }
        .onChange(of: pauseSignal) { _, _ in
            if isPlaying { player?.pause(); isPlaying = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .triStopPlayback)) { _ in
            player?.pause()
            isPlaying = false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item.asset.mediaType {
        case .video:
            ZStack {
                if let player { VideoLayer(player: player) } else { Color.black.opacity(0.2) }
                if showCover, let img = item.thumbnail {
                    Image(uiImage: img).resizable().scaledToFit()
                        .transition(.opacity)
                }
            }
        default:
            if let img = item.thumbnail {
                Image(uiImage: img).resizable().scaledToFit()
            } else {
                Color.black.opacity(0.2)
            }
        }
    }

    private func loadIfNeeded() async {
        guard item.asset.mediaType == .video else { return }
        cleanup()
        player = nil
        looper = nil
        isPlaying = false
        current = 0
        duration = 0
        isLoading = true
        showCover = true

        if let cached = VideoPreloader.shared.peek(item.asset) {
            DispatchQueue.main.async {
                self.isLoading = false
                self.setup(with: cached)
            }
            return
        }

        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        PHCachingImageManager().requestPlayerItem(forVideo: item.asset, options: opts) { playerItem, _ in
            DispatchQueue.main.async {
                self.isLoading = false
                guard let pi = playerItem else { return }
                self.setup(with: pi)
            }
        }
    }

    private func setup(with item: AVPlayerItem) {
        item.preferredForwardBufferDuration = 2
        item.preferredPeakBitRate = 2_500_000

        let q = AVQueuePlayer()
        q.automaticallyWaitsToMinimizeStalling = true
        let l = AVPlayerLooper(player: q, templateItem: item)

        player = q
        looper = l
        isMuted = false
        isPlaying = true

        readyObserver = q.currentItem?.observe(\.status, options: [.initial, .new]) { _, _ in
            DispatchQueue.main.async {
                if q.currentItem?.status == .readyToPlay {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        self.showCover = false
                    }
                }
            }
        }

        q.play()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            q.currentItem?.preferredPeakBitRate = 0
        }

        if #available(iOS 16.0, *) {
            Task {
                do {
                    let d = try await item.asset.load(.duration)
                    DispatchQueue.main.async { self.duration = CMTimeGetSeconds(d) }
                } catch {
                    DispatchQueue.main.async { self.duration = CMTimeGetSeconds(item.asset.duration) }
                }
            }
        } else {
            duration = CMTimeGetSeconds(item.asset.duration)
        }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = q.addPeriodicTimeObserver(forInterval: interval, queue: .main) { t in
            current = CMTimeGetSeconds(t)
        }
    }

    private func togglePlay() {
        guard let player else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }

    private func toggleMute() {
        guard let player else { return }
        player.isMuted.toggle()
        isMuted = player.isMuted
    }

    private func seek(to seconds: Double) {
        guard let player else { return }
        let target = max(0, min(seconds, duration))
        let t = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        current = target
    }

    private func cleanup() {
        if let player, let obs = timeObserver { player.removeTimeObserver(obs) }
        timeObserver = nil
        readyObserver = nil
        player?.pause()
        looper = nil
        player = nil
    }
}

// MARK: - Helpers
extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

func formatBytes(_ bytes: Int) -> String {
    let b = Double(bytes)
    let go = 1024.0*1024.0*1024.0
    let mo = 1024.0*1024.0
    if b >= go { return String(format: "%.1f Go", b/go) }
    if b >= mo { return String(format: "%.1f Mo", b/mo) }
    if b >= 1024 { return String(format: "%.0f Ko", b/1024.0) }
    return "\(bytes) o"
}

// MARK: - Perceptual hash + Buckets + Union-Find (doublons)
enum PerceptualHash {
    static func aHash(_ image: UIImage) -> UInt64 {
        guard let bytes = grayscaleBytes(image, width: 8, height: 8) else { return 0 }
        let avg = bytes.reduce(0) { $0 + Int($1) } / bytes.count
        var h: UInt64 = 0
        for (i, px) in bytes.enumerated() { if px >= avg { h |= (1 << UInt64(63 - i)) } }
        return h
    }
    static func dHash(_ image: UIImage) -> UInt64 {
        guard let g = grayscaleBytes(image, width: 9, height: 8) else { return 0 }
        var h: UInt64 = 0; var bit = 63
        for row in 0..<8 {
            let base = row*9
            for col in 0..<8 {
                if g[base+col] > g[base+col+1] { h |= (1 << UInt64(bit)) }
                bit -= 1
            }
        }
        return h
    }
    private static func grayscaleBytes(_ uiImage: UIImage, width: Int, height: Int) -> [UInt8]? {
        guard let cg = uiImage.cgImage else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return nil }
        let p = data.bindMemory(to: UInt8.self, capacity: width*height)
        return Array(UnsafeBufferPointer(start: p, count: width*height))
    }
}

final class Buckets64 {
    private let bitsPerBand: Int
    private let bands: Int
    private var maps: [ [UInt64:Set<Int>] ]

    init(bitsPerBand: Int) {
        self.bitsPerBand = max(1, bitsPerBand)
        self.bands = max(1, 64 / self.bitsPerBand)
        self.maps = Array(repeating: [:], count: bands)
    }
    func add(_ hash: UInt64, index: Int) {
        for b in 0..<bands {
            let key = band(hash, b)
            maps[b][key, default: []].insert(index)
        }
    }
    func candidates(for hash: UInt64) -> Set<Int> {
        var r: Set<Int> = []
        for b in 0..<bands {
            let key = band(hash, b)
            if let s = maps[b][key] { r.formUnion(s) }
        }
        return r
    }
    private func band(_ h: UInt64, _ b: Int) -> UInt64 {
        let shift = 64 - (b+1)*bitsPerBand
        let mask: UInt64 = (bitsPerBand >= 64) ? ~0 : ((1 << UInt64(bitsPerBand)) - 1)
        return (h >> UInt64(max(0, shift))) & mask
    }
}

struct UnionFind {
    private var parent: [Int]; private var rank: [Int]
    init(count: Int) { parent = Array(0..<count); rank = Array(repeating: 0, count: count) }
    mutating func find(_ x: Int) -> Int { if parent[x]==x { return x }; parent[x] = find(parent[x]); return parent[x] }
    mutating func union(_ a: Int, _ b: Int) {
        var x = find(a), y = find(b); if x==y { return }
        if rank[x] < rank[y] { swap(&x, &y) }
        parent[y] = x; if rank[x]==rank[y] { rank[x] += 1 }
    }
}

private struct ThumbsCenterPrefKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct ContainerCenterPrefKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}                                   


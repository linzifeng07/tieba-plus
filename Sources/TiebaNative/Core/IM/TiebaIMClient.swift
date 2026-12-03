// 贴吧私信 WebSocket 客户端（ws://im.tieba.baidu.com:8000，Subprotocol=chat，
// Sec-WebSocket-Extensions=im_version=2.3）。
// 覆盖：CMD 1001 RSA+AES 握手、CMD 202003 增量拉取、CMD 202006 实时推送、
// CMD 205001 发送文本/表情(msgType=1)与图片(msgType=2)、CMD 205006 上报已读。
import CommonCrypto
import Foundation
import Network
import Security
import SwiftProtobuf
import UIKit
import os

private let imLog = Logger(subsystem: "com.tiebalite.app", category: "im")

enum TiebaIMConnectionState: Equatable, Sendable {
  case disconnected
  case connecting
  case connected
  case failed(String)
}

enum TiebaIMClientError: LocalizedError, Sendable {
  case notLoggedIn
  case invalidPeer
  case emptyContent
  case connectionFailed(String)
  case disconnected
  case timeout
  case identityMismatch
  case serverError(code: Int32, message: String)
  case blocked(code: Int32, message: String)
  case invalidResponse

  var errorDescription: String? {
    switch self {
    case .notLoggedIn: return "请先登录百度账号后再使用私信"
    case .invalidPeer: return "无效的私信对象"
    case .emptyContent: return "私信内容不能为空"
    case .connectionFailed(let detail): return "私信连接失败：\(detail)"
    case .disconnected: return "私信连接已断开，请重试"
    case .timeout: return "私信请求超时，请检查网络后重试"
    case .identityMismatch: return "私信会话身份校验异常，已自动断开并阻止操作，请重试或重新登录"
    case .serverError(let code, let message):
      return message.isEmpty ? "私信服务返回错误（\(code)）" : message
    case .blocked(let code, let message):
      return message.isEmpty ? "发送受限（错误码 \(code)），请勿频繁重试" : "\(message)（\(code)）"
    case .invalidResponse: return "私信服务端响应解析失败"
    }
  }
}

private struct TiebaIMDeviceIdentity: Sendable {
  let imCuid: String
  let fullCuid: String
  let androidId: String
  let clientId: String
}

// MARK: - 底层 WebSocket 传输与协议 Actor

private actor TiebaIMSocketActor {
  /// 必须用 `.url(...)` 端点（而非 `.hostPort`）建 NWConnection：
  /// iOS 14–16 的 `libnetwork.dylib` (`nw_ws_create_client_request` → `nw_endpoint_copy_cfurl`)
  /// 仅接受 URL 端点（type == 4），传入 `.hostPort` 会在 TCP 建连后传 NULL 给
  /// `CFStringCreateWithCString` 导致 `_platform_strlen(NULL)` 闪退。
  private static let wsURL = URL(string: "ws://im.tieba.baidu.com:8000/")!
  private static let clientVersion = "22.15.1.0"
  private static let privateGroupType: Int32 = 6

  private static let cmdUpdateClientInfo: UInt32 = 1001
  private static let cmdGetGroupMsg: UInt32 = 202003
  private static let cmdPushNotify: UInt32 = 202006
  private static let cmdSendPersonalMsg: UInt32 = 205001
  private static let cmdCommitReceivedPmsg: UInt32 = 205006

  private let queue = DispatchQueue(label: "com.tiebalite.im.ws", qos: .userInitiated)
  private var connection: NWConnection?
  private var connectionGeneration: UInt64 = 0
  private var aesKey: Data?
  private var reqIdCounter: UInt32 = UInt32(max(1, Int64(Date().timeIntervalSince1970) & 0x7FFF_FFFF))
  private var pending: [UInt32: CheckedContinuation<Data, Error>] = [:]
  private var heartbeatTask: Task<Void, Never>?
  private var connectingTask: Task<Void, Error>?
  private var isSyncing = false

  private static let imCuidMigrationKey = "@tiebalite:im_cuid_v2_migrated"

  private var connectedBduss = ""
  private var connectedCuid = ""
  private var verifiedHandshake = false
  private var didMigrateStalePrivGids = false
  private var myUid: Int64 = 0
  private var privGid: Int64 = 0
  private var serverLastMsgId: Int64 = 0
  private var heartbeatSeconds: Int = 60

  private let onStateChange: @Sendable (TiebaIMConnectionState) -> Void
  private let onPushSignal: @Sendable () -> Void

  init(
    onStateChange: @escaping @Sendable (TiebaIMConnectionState) -> Void,
    onPushSignal: @escaping @Sendable () -> Void
  ) {
    self.onStateChange = onStateChange
    self.onPushSignal = onPushSignal
  }

  func currentOwnerUid() -> String {
    if myUid > 0 { return String(myUid) }
    return TiebaBackgroundSnapshot.shared.uid
  }

  func currentPrivGid() -> Int64 {
    privGid
  }

  func isConnectedForCurrentAccount() -> Bool {
    let snapshot = TiebaBackgroundSnapshot.shared
    let bduss = snapshot.bduss
    let expectedUid = Int64(snapshot.uid) ?? 0
    guard connection != nil,
      aesKey != nil,
      verifiedHandshake,
      !bduss.isEmpty,
      bduss == connectedBduss,
      !connectedCuid.isEmpty,
      !connectedCuid.hasPrefix("-|"),
      myUid > 0
    else { return false }
    if expectedUid > 0 && myUid != expectedUid { return false }
    return true
  }

  private func migrateStalePrivGidsIfNeeded() {
    guard !didMigrateStalePrivGids else { return }
    didMigrateStalePrivGids = true
    let kvFlag = TiebaKvStore.shared.get(key: Self.imCuidMigrationKey)
    let udFlag = UserDefaults.standard.string(forKey: Self.imCuidMigrationKey)
    if kvFlag == "1" || udFlag == "1" { return }
    TiebaIMStore.shared.clearAllPrivGids()
    try? TiebaKvStore.shared.set(key: Self.imCuidMigrationKey, value: "1")
    UserDefaults.standard.set("1", forKey: Self.imCuidMigrationKey)
  }

  private func resolveDeviceIdentity(for snapshot: TiebaBackgroundSnapshot) -> TiebaIMDeviceIdentity {
    let scopeKey: String
    if !snapshot.uid.isEmpty {
      scopeKey = "uid_\(snapshot.uid)"
    } else {
      scopeKey = "bd_\(Self.sha256HexPrefix(snapshot.bduss, length: 16))"
    }

    let uuidKey = "@tiebalite:im_uuid_\(scopeKey)"
    let androidIdKey = "@tiebalite:im_android_id_\(scopeKey)"
    let clientIdKey = "@tiebalite:im_client_id_\(scopeKey)"

    let uuid = Self.loadOrCreateIdentityValue(key: uuidKey) {
      UUID().uuidString.lowercased()
    }
    let androidId = Self.loadOrCreateIdentityValue(key: androidIdKey) {
      Self.randomHexString(byteCount: 8)
    }
    let clientId = Self.loadOrCreateIdentityValue(key: clientIdKey) {
      let ms = Int64(Date().timeIntervalSince1970 * 1000)
      let suffix = Int.random(in: 100...999)
      return "wappc_\(ms)_\(suffix)"
    }

    let imCuid = "baidutiebaapp\(uuid)"
    return TiebaIMDeviceIdentity(
      imCuid: imCuid,
      fullCuid: "\(imCuid)|com.baidu.tieba\(Self.clientVersion)",
      androidId: androidId,
      clientId: clientId
    )
  }

  private static func loadOrCreateIdentityValue(key: String, generator: () -> String) -> String {
    if let stored = TiebaKvStore.shared.get(key: key), !stored.isEmpty, stored != "-" {
      return stored
    }
    if let ud = UserDefaults.standard.string(forKey: key), !ud.isEmpty, ud != "-" {
      try? TiebaKvStore.shared.set(key: key, value: ud)
      return ud
    }
    let generated = generator()
    try? TiebaKvStore.shared.set(key: key, value: generated)
    UserDefaults.standard.set(generated, forKey: key)
    return generated
  }

  private static func randomHexString(byteCount: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    if status != errSecSuccess {
      for i in 0..<byteCount {
        bytes[i] = UInt8.random(in: 0...255)
      }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  private static func sha256HexPrefix(_ input: String, length: Int) -> String {
    let data = Data(input.utf8)
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
      _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    return String(hex.prefix(length))
  }

  private static func buildDeviceJSON(identity: TiebaIMDeviceIdentity) -> String {
    let nowMs = String(Int64(Date().timeIntervalSince1970 * 1000))
    let payload: [String: String] = [
      "_client_id": identity.clientId,
      "_client_type": "2",
      "_client_version": Self.clientVersion,
      "_msg_status": "1",
      "android_id": identity.androidId,
      "cuid": identity.imCuid,
      "cuid_galaxy2": identity.imCuid,
      "cuid_gid": "",
      "timestamp": nowMs,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]),
      let json = String(data: data, encoding: .utf8)
    {
      return json
    }
    return "{\"_client_id\":\"\(identity.clientId)\",\"_client_type\":\"2\",\"_client_version\":\"\(Self.clientVersion)\",\"_msg_status\":\"1\",\"android_id\":\"\(identity.androidId)\",\"cuid\":\"\(identity.imCuid)\",\"cuid_galaxy2\":\"\(identity.imCuid)\",\"cuid_gid\":\"\",\"timestamp\":\"\(nowMs)\"}"
  }

  func disconnect() {
    connectingTask?.cancel()
    connectingTask = nil
    tearDownConnection(notifyState: .disconnected)
  }

  func ensureConnected() async throws {
    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.bduss.isEmpty else {
      disconnect()
      throw TiebaIMClientError.notLoggedIn
    }
    if isConnectedForCurrentAccount() { return }
    if let existing = connectingTask {
      try await existing.value
      return
    }
    let task = Task<Void, Error> {
      try await self.performConnectAndHandshake(snapshot: snapshot)
    }
    connectingTask = task
    defer { connectingTask = nil }
    try await task.value
  }

  private func performConnectAndHandshake(snapshot: TiebaBackgroundSnapshot) async throws {
    migrateStalePrivGidsIfNeeded()
    tearDownConnection(notifyState: .connecting)

    let identity = resolveDeviceIdentity(for: snapshot)
    guard !identity.imCuid.isEmpty, identity.imCuid != "-", !identity.fullCuid.hasPrefix("-|") else {
      throw TiebaIMClientError.connectionFailed("无效的私信设备标识")
    }

    let wsSecKey = try TiebaIMCrypto.generateSecretKey()
    let derivedAESKey = try TiebaIMCrypto.deriveAESKey(from: wsSecKey)
    let rsaSecret = try TiebaIMCrypto.encryptRSAKey(wsSecKey)

    let wsOptions = NWProtocolWebSocket.Options()
    wsOptions.autoReplyPing = true
    wsOptions.maximumMessageSize = 16 * 1024 * 1024
    // 贴吧 IM 服务端固定在 101 响应里回传 `Sec-WebSocket-Protocol: chat`；
    // RFC 6455 客户端必须显式声明该 subprotocol，否则系统网络栈会拒绝握手。
    wsOptions.setSubprotocols(["chat"])
    wsOptions.setAdditionalHeaders([
      ("Sec-WebSocket-Extensions", "im_version=2.3"),
      ("Accept-Encoding", "gzip"),
      ("User-Agent", "tieba/\(Self.clientVersion)"),
    ])
    let params = NWParameters.tcp
    params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

    let conn = NWConnection(to: .url(Self.wsURL), using: params)
    connectionGeneration &+= 1
    let gen = connectionGeneration
    connection = conn
    aesKey = derivedAESKey
    connectedBduss = snapshot.bduss
    connectedCuid = identity.fullCuid

    do {
      try await openConnection(conn, generation: gen)
      startReceiveLoop(conn, generation: gen)

      // CMD 1001 握手鉴权（不压缩、不加密，仅 RSA 加密 secretKey）。
      // 严禁使用共享占位 CUID（如 "-|com.baidu.tieba..."），否则百度 IM 网关会按 CUID 串号！
      var dataReq = TiebaIM_UpdateClientInfoReqIdl.DataReq()
      dataReq.bduss = snapshot.bduss
      dataReq.device = Self.buildDeviceJSON(identity: identity)
      dataReq.secretKey = rsaSecret
      if !snapshot.stoken.isEmpty {
        dataReq.stoken = snapshot.stoken
      }
      var req = TiebaIM_UpdateClientInfoReqIdl()
      req.cuid = identity.fullCuid
      req.data = dataReq

      let resBytes = try await sendRequest(
        payload: try req.serializedData(),
        cmd: Self.cmdUpdateClientInfo,
        compress: false,
        encrypt: false,
        timeoutSeconds: 12
      )
      let res = try TiebaIM_UpdateClientInfoResIdl(serializedBytes: resBytes)
      if let err = res.error, err.errorno != 0 {
        throw TiebaIMClientError.serverError(code: err.errorno, message: err.usermsg)
      }
      guard let dataRes = res.data else {
        throw TiebaIMClientError.invalidResponse
      }
      let serverUid = dataRes.userInfo?.userId ?? 0
      let expectedUid = Int64(snapshot.uid) ?? 0
      guard serverUid > 0 else {
        throw TiebaIMClientError.serverError(code: -1, message: "登录态已失效，请重新登录")
      }
      if dataRes.isUserAvailable != 0 && dataRes.isUserAvailable != serverUid {
        throw TiebaIMClientError.serverError(code: -1, message: "登录态已失效，请重新登录")
      }
      if expectedUid > 0 && serverUid != expectedUid {
        imLog.error("IM handshake UID mismatch expected=\(expectedUid, privacy: .public) server=\(serverUid, privacy: .public)")
        throw TiebaIMClientError.identityMismatch
      }
      guard TiebaBackgroundSnapshot.shared.bduss == snapshot.bduss else {
        throw TiebaIMClientError.disconnected
      }
      myUid = serverUid
      verifiedHandshake = true

      if let privGroup = dataRes.groupInfo.first(where: { $0.groupType == Self.privateGroupType }) {
        privGid = privGroup.groupId
        serverLastMsgId = privGroup.lastMsgId
        TiebaIMStore.shared.saveAccountCursor(
          ownerUid: String(serverUid),
          privGid: privGroup.groupId,
          lastPulledMsgId: 0
        )
      } else {
        let saved = TiebaIMStore.shared.accountCursor(ownerUid: String(serverUid))
        privGid = saved.privGid
      }
      if let interval = dataRes.heartbeatInterval.first, interval > 0 {
        heartbeatSeconds = min(max(Int(interval), 30), 180)
      } else {
        heartbeatSeconds = 60
      }

      startHeartbeatLoop(generation: gen)
      onStateChange(.connected)
      imLog.notice("IM connected uid=\(serverUid, privacy: .public) privGid=\(self.privGid, privacy: .public)")
    } catch {
      tearDownConnection(notifyState: .failed(error.localizedDescription))
      throw error
    }
  }

  private func openConnection(_ conn: NWConnection, generation: UInt64) async throws {
    let gate = TiebaMutex<Bool>(false)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let finish: @Sendable (Result<Void, Error>) -> Void = { result in
        let shouldResume = gate.withLock { done -> Bool in
          guard !done else { return false }
          done = true
          return true
        }
        guard shouldResume else { return }
        continuation.resume(with: result)
      }

      conn.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          finish(.success(()))
        case .failed(let error):
          finish(.failure(TiebaIMClientError.connectionFailed(error.localizedDescription)))
          Task { await self?.handleConnectionClosed(generation: generation, reason: error.localizedDescription) }
        case .cancelled:
          finish(.failure(TiebaIMClientError.disconnected))
        default:
          break
        }
      }

      queue.asyncAfter(deadline: .now() + 10) {
        let timedOut = gate.withLock { done -> Bool in
          guard !done else { return false }
          done = true
          return true
        }
        guard timedOut else { return }
        conn.cancel()
        continuation.resume(throwing: TiebaIMClientError.timeout)
      }

      conn.start(queue: queue)
    }
  }

  private func startReceiveLoop(_ conn: NWConnection, generation: UInt64) {
    conn.receiveMessage { [weak self] content, context, _, error in
      guard let self else { return }
      Task {
        await self.handleReceivedMessage(
          conn: conn,
          generation: generation,
          content: content,
          context: context,
          error: error
        )
      }
    }
  }

  private func handleReceivedMessage(
    conn: NWConnection,
    generation: UInt64,
    content: Data?,
    context: NWConnection.ContentContext?,
    error: NWError?
  ) {
    guard generation == connectionGeneration, connection === conn else { return }

    if let error {
      handleConnectionClosed(generation: generation, reason: error.localizedDescription)
      return
    }

    if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
      meta.opcode == .close
    {
      handleConnectionClosed(generation: generation, reason: "server closed")
      return
    }

    if let data = content, !data.isEmpty {
      do {
        let unpacked = try TiebaIMCrypto.unpackFrame(data, aesKey: aesKey)
        if unpacked.cmd == Self.cmdPushNotify {
          handlePushNotify(payload: unpacked.payload)
        } else if let cont = pending.removeValue(forKey: unpacked.reqId) {
          cont.resume(returning: unpacked.payload)
        }
      } catch {
        imLog.error("IM frame unpack failed: \(error.localizedDescription, privacy: .public)")
      }
    }

    startReceiveLoop(conn, generation: generation)
  }

  private func handlePushNotify(payload: Data) {
    guard let push = try? TiebaIM_PushNotifyResIdl(serializedBytes: payload) else {
      onPushSignal()
      return
    }
    let hasPrivatePush = push.multiMsg.contains { item in
      guard let info = item.data else { return false }
      return info.groupType == Self.privateGroupType || (privGid > 0 && info.groupId == privGid)
    }
    if hasPrivatePush || push.multiMsg.isEmpty {
      onPushSignal()
    }
  }

  private func startHeartbeatLoop(generation: UInt64) {
    heartbeatTask?.cancel()
    let interval = heartbeatSeconds
    heartbeatTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await tiebaSleep(seconds: Double(interval))
        guard !Task.isCancelled, let self else { return }
        await self.sendPingIfCurrent(generation: generation)
      }
    }
  }

  private func sendPingIfCurrent(generation: UInt64) {
    guard generation == connectionGeneration, let conn = connection else { return }
    let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
    let ctx = NWConnection.ContentContext(identifier: "im-ping", metadata: [meta])
    conn.send(content: Data(), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
  }

  private func handleConnectionClosed(generation: UInt64, reason: String) {
    guard generation == connectionGeneration else { return }
    imLog.notice("IM connection closed: \(reason, privacy: .public)")
    tearDownConnection(notifyState: .disconnected)
  }

  private func tearDownConnection(notifyState: TiebaIMConnectionState) {
    heartbeatTask?.cancel()
    heartbeatTask = nil
    connectionGeneration &+= 1
    if let conn = connection {
      conn.stateUpdateHandler = nil
      conn.cancel()
      connection = nil
    }
    aesKey = nil
    connectedBduss = ""
    connectedCuid = ""
    myUid = 0
    privGid = 0
    serverLastMsgId = 0
    verifiedHandshake = false
    let waiters = pending
    pending.removeAll()
    for (_, cont) in waiters {
      cont.resume(throwing: TiebaIMClientError.disconnected)
    }
    onStateChange(notifyState)
  }

  private func sendRequest(
    payload: Data,
    cmd: UInt32,
    compress: Bool = false,
    encrypt: Bool = true,
    timeoutSeconds: Int = 15
  ) async throws -> Data {
    guard let conn = connection else {
      throw TiebaIMClientError.disconnected
    }
    reqIdCounter &+= 1
    let reqId = reqIdCounter
    let frame = try TiebaIMCrypto.packFrame(
      payload: payload,
      cmd: cmd,
      reqId: reqId,
      aesKey: aesKey,
      compress: compress,
      encrypt: encrypt
    )

    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
      pending[reqId] = continuation

      let timeoutTask = Task { [weak self] in
        try? await tiebaSleep(seconds: Double(timeoutSeconds))
        await self?.failPending(reqId: reqId, error: TiebaIMClientError.timeout)
      }

      let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
      let ctx = NWConnection.ContentContext(identifier: "im-req-\(reqId)", metadata: [meta])
      conn.send(content: frame, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
        if let err {
          timeoutTask.cancel()
          Task { await self?.failPending(reqId: reqId, error: TiebaIMClientError.connectionFailed(err.localizedDescription)) }
        }
      })
    }
  }

  private func failPending(reqId: UInt32, error: Error) {
    if let cont = pending.removeValue(forKey: reqId) {
      cont.resume(throwing: error)
    }
  }

  // MARK: - 业务指令

  /// 拉取私信列表（CMD 202003）。返回是否有新消息落库。
  func syncMessages(activeChatPeerUid: Int64?) async throws -> Bool {
    try await ensureConnected()
    guard isConnectedForCurrentAccount(), myUid > 0 else {
      tearDownConnection(notifyState: .disconnected)
      throw TiebaIMClientError.identityMismatch
    }
    guard !isSyncing else { return false }
    isSyncing = true
    defer { isSyncing = false }

    let verifiedUid = myUid
    let verifiedCuid = connectedCuid
    let ownerUid = String(verifiedUid)
    let savedCursor = TiebaIMStore.shared.accountCursor(ownerUid: ownerUid)
    if privGid == 0, savedCursor.privGid > 0 {
      privGid = savedCursor.privGid
    }
    guard privGid > 0 else { return false }

    var cursor = savedCursor.lastPulledMsgId
    var totalChanged = false

    func pullBatch(from lastMsgId: Int64) async throws -> (messages: [TiebaIM_MsgInfo], hasMore: Bool) {
      var groupLast = TiebaIM_GroupLastId()
      groupLast.groupId = privGid
      groupLast.lastMsgId = lastMsgId

      var dataReq = TiebaIM_GetGroupMsgReqIdl.DataReq()
      dataReq.width = 1080
      dataReq.height = 1920
      dataReq.smallWidth = 360
      dataReq.smallHeight = 360
      dataReq.groupMids = [groupLast]
      dataReq.gettype = "1"

      var req = TiebaIM_GetGroupMsgReqIdl()
      req.cuid = verifiedCuid
      req.data = dataReq

      let resBytes = try await sendRequest(
        payload: try req.serializedData(),
        cmd: Self.cmdGetGroupMsg,
        compress: false,
        encrypt: true,
        timeoutSeconds: 15
      )
      let res = try TiebaIM_GetGroupMsgResIdl(serializedBytes: resBytes)
      if let err = res.error, err.errorno != 0 {
        throw TiebaIMClientError.serverError(code: err.errorno, message: err.usermsg)
      }
      guard let dataRes = res.data else { return ([], false) }

      var collected: [TiebaIM_MsgInfo] = []
      var hasMore = false
      for group in dataRes.groupMsg {
        let gType = group.groupInfo?.groupType ?? 0
        let gId = group.groupInfo?.groupId ?? 0
        if gType == Self.privateGroupType || gId == privGid || dataRes.groupMsg.count == 1 {
          collected.append(contentsOf: group.msgList)
          if group.hasMore != 0 { hasMore = true }
        }
      }
      if let userMsgs = dataRes.userMsg?.msgs, !userMsgs.isEmpty {
        collected.append(contentsOf: userMsgs)
      }
      return (collected, hasMore)
    }

    var pageCount = 0
    var triedFallbackWindow = false
    while pageCount < 5 {
      pageCount += 1
      let batch = try await pullBatch(from: cursor)
      var batchMaxMsgId: Int64 = cursor

      if batch.messages.isEmpty && cursor == 0 && serverLastMsgId > 0 && !triedFallbackWindow {
        triedFallbackWindow = true
        let fallbackCursor = max(0, serverLastMsgId - 30)
        if fallbackCursor > 0 {
          cursor = fallbackCursor
          continue
        }
      }

      for msg in batch.messages {
        if msg.msgId > batchMaxMsgId { batchMaxMsgId = msg.msgId }

        if msg.msgType == 22 {
          if let readMsgId = TiebaIMContentParser.parseReadReceipt(msg.content) {
            let fromUid = msg.userId != 0 ? msg.userId : (msg.userInfo?.userId ?? 0)
            if fromUid > 0, fromUid != verifiedUid {
              TiebaIMStore.shared.updatePeerReadReceipt(ownerUid: ownerUid, peerUid: fromUid, readMsgId: readMsgId)
              totalChanged = true
            }
          }
          continue
        }

        let senderUid = msg.userId != 0 ? msg.userId : (msg.userInfo?.userId ?? 0)
        let targetUid = msg.toUid != 0 ? msg.toUid : (msg.toUserInfo?.userId ?? 0)
        if senderUid != verifiedUid && targetUid != 0 && targetUid != verifiedUid {
          continue
        }
        let isOutgoing = (senderUid == verifiedUid && verifiedUid > 0)
        let peerUid: Int64
        let peerInfo: TiebaIM_UserInfo?
        if isOutgoing {
          peerUid = targetUid
          peerInfo = msg.toUserInfo
        } else {
          peerUid = senderUid
          peerInfo = msg.userInfo
        }
        guard peerUid > 0 else { continue }

        let peerName = peerInfo.map { info -> String in
          if !info.userNameShow.isEmpty { return info.userNameShow }
          if !info.nickName.isEmpty { return info.nickName }
          return info.userName
        } ?? ""
        let peerPortrait = peerInfo?.portrait ?? ""

        let inserted = TiebaIMStore.shared.upsertServerMessage(
          ownerUid: ownerUid,
          peerUid: peerUid,
          peerName: peerName,
          peerPortrait: peerPortrait,
          senderUid: senderUid,
          isOutgoing: isOutgoing,
          msgId: msg.msgId,
          recordId: msg.recordId,
          msgType: msg.msgType,
          rawContent: msg.content,
          duration: msg.duration,
          link: msg.link,
          createTime: Int64(msg.createTime),
          isActiveChat: activeChatPeerUid == peerUid
        )
        if inserted { totalChanged = true }
      }

      if batchMaxMsgId > cursor {
        cursor = batchMaxMsgId
        TiebaIMStore.shared.saveAccountCursor(
          ownerUid: ownerUid,
          privGid: privGid,
          lastPulledMsgId: cursor
        )
      } else {
        if savedCursor.lastPulledMsgId == 0 && serverLastMsgId > 0 {
          TiebaIMStore.shared.saveAccountCursor(
            ownerUid: ownerUid,
            privGid: privGid,
            lastPulledMsgId: serverLastMsgId
          )
        }
        break
      }

      if !batch.hasMore {
        break
      }
    }

    return totalChanged
  }

  /// 发送私信（CMD 205001）：msgType=1 文本/表情；msgType=2 图片 JSON。
  func sendPersonalMessage(
    toUid: Int64,
    msgType: Int32,
    content: String,
    recordId: Int64
  ) async throws -> (msgId: Int64, groupId: Int64, recordId: Int64) {
    try await ensureConnected()
    guard isConnectedForCurrentAccount(), myUid > 0 else {
      tearDownConnection(notifyState: .disconnected)
      throw TiebaIMClientError.identityMismatch
    }
    let verifiedUid = myUid

    var dataReq = TiebaIM_CommitPersonalMsgReqIdl.DataReq()
    if privGid > 0 { dataReq.groupId = privGid }
    dataReq.toUid = toUid
    dataReq.msgType = msgType
    dataReq.content = content
    dataReq.recordId = recordId

    var req = TiebaIM_CommitPersonalMsgReqIdl()
    req.data = dataReq

    let resBytes = try await sendRequest(
      payload: try req.serializedData(),
      cmd: Self.cmdSendPersonalMsg,
      compress: false,
      encrypt: true,
      timeoutSeconds: 15
    )
    let res = try TiebaIM_CommitPersonalMsgResIdl(serializedBytes: resBytes)
    if let err = res.error, err.errorno != 0 {
      throw TiebaIMClientError.serverError(code: err.errorno, message: err.usermsg)
    }
    guard let dataRes = res.data else {
      throw TiebaIMClientError.invalidResponse
    }
    if let block = dataRes.blockInfo, block.blockErrno != 0 {
      throw TiebaIMClientError.blocked(code: block.blockErrno, message: block.blockErrmsg)
    }
    guard dataRes.msgId > 0 else {
      throw TiebaIMClientError.serverError(code: -3, message: "私信发送未成功，请勿频繁重试")
    }
    if dataRes.toUid > 0 && dataRes.toUid != toUid {
      throw TiebaIMClientError.invalidResponse
    }
    if dataRes.groupId > 0 && dataRes.toUserType == 0 && verifiedHandshake && myUid == verifiedUid {
      privGid = dataRes.groupId
      TiebaIMStore.shared.saveAccountCursor(
        ownerUid: String(verifiedUid),
        privGid: dataRes.groupId,
        lastPulledMsgId: 0
      )
    }
    return (
      msgId: dataRes.msgId,
      groupId: dataRes.groupId,
      recordId: dataRes.recordId > 0 ? dataRes.recordId : recordId
    )
  }

  /// 上报私信已读（CMD 205006，msgType=22）。
  func markReadOnServer(peerUid: Int64, msgId: Int64) async {
    guard peerUid > 0, msgId > 0 else { return }
    do {
      try await ensureConnected()
      guard isConnectedForCurrentAccount(), privGid > 0 else { return }
      var dataReq = TiebaIM_CommitReceivedPmsgReqIdl.DataReq()
      dataReq.groupId = privGid
      dataReq.toUid = peerUid
      dataReq.msgType = 22
      dataReq.msgId = msgId

      var req = TiebaIM_CommitReceivedPmsgReqIdl()
      req.data = dataReq

      _ = try await sendRequest(
        payload: try req.serializedData(),
        cmd: Self.cmdCommitReceivedPmsg,
        compress: false,
        encrypt: true,
        timeoutSeconds: 10
      )
    } catch {
      imLog.debug("IM markRead failed: \(error.localizedDescription, privacy: .public)")
    }
  }
}

// MARK: - 主线程门面

@MainActor
final class TiebaIMClient {
  static let shared = TiebaIMClient()

  /// 会话列表 / 聊天消息 / 连接状态变化通知。
  static let didUpdateNotification = Notification.Name("TiebaIMDidUpdate")

  private(set) var connectionState: TiebaIMConnectionState = .disconnected
  /// 当前正在打开的聊天对端 UID（用于实时到达消息时直接标已读、不累加红点）。
  var activeChatPeerUid: Int64?

  private var socketActor: TiebaIMSocketActor!
  private var observersInstalled = false
  private var reconnectTask: Task<Void, Never>?
  private var backfillInFlight: Set<Int64> = []
  private var lastKnownBduss = ""

  private init() {
    self.socketActor = TiebaIMSocketActor(
      onStateChange: { [weak self] state in
        Task { @MainActor in
          self?.handleStateChange(state)
        }
      },
      onPushSignal: { [weak self] in
        Task { @MainActor in
          self?.handlePushArrived()
        }
      }
    )
    installLifecycleObservers()
  }

  private func installLifecycleObservers() {
    guard !observersInstalled else { return }
    observersInstalled = true
    lastKnownBduss = TiebaBackgroundSnapshot.shared.bduss

    NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      onMain { self?.handleSessionChanged() }
    }

    NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      onMain {
        if TiebaSession.isLoggedIn {
          self?.connectAndSyncIfNeeded()
        }
      }
    }

    NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      onMain {
        self?.reconnectTask?.cancel()
        self?.reconnectTask = nil
        Task { await self?.socketActor.disconnect() }
      }
    }
  }

  private func handleSessionChanged() {
    let currentBduss = TiebaBackgroundSnapshot.shared.bduss
    guard currentBduss != lastKnownBduss else { return }
    lastKnownBduss = currentBduss
    reconnectTask?.cancel()
    reconnectTask = nil
    backfillInFlight.removeAll()
    Task {
      await socketActor.disconnect()
      if TiebaSession.isLoggedIn {
        await MainActor.run { self.connectAndSyncIfNeeded(forceSync: true) }
      } else {
        await MainActor.run { self.postUpdate(peerUid: nil) }
      }
    }
  }

  private func handleStateChange(_ state: TiebaIMConnectionState) {
    connectionState = state
    postUpdate(peerUid: nil)

    if case .disconnected = state,
      TiebaSession.isLoggedIn,
      UIApplication.shared.applicationState == .active
    {
      scheduleReconnect()
    }
  }

  private func scheduleReconnect() {
    guard reconnectTask == nil else { return }
    reconnectTask = Task { @MainActor [weak self] in
      try? await tiebaSleep(seconds: 4)
      guard let self, !Task.isCancelled else { return }
      self.reconnectTask = nil
      guard TiebaSession.isLoggedIn, UIApplication.shared.applicationState == .active else { return }
      self.connectAndSyncIfNeeded()
    }
  }

  private func handlePushArrived() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = try? await self.syncNow()
    }
  }

  // MARK: - 对外接口

  var activeOwnerUid: String {
    let uid = TiebaSession.activeUid
    return uid.isEmpty ? TiebaBackgroundSnapshot.shared.uid : uid
  }

  func conversations() -> [TiebaDMConversation] {
    TiebaIMStore.shared.conversations(ownerUid: activeOwnerUid)
  }

  func conversation(peerUid: Int64) -> TiebaDMConversation? {
    TiebaIMStore.shared.conversation(ownerUid: activeOwnerUid, peerUid: peerUid)
  }

  func messages(peerUid: Int64) -> [TiebaDMMessage] {
    TiebaIMStore.shared.messages(ownerUid: activeOwnerUid, peerUid: peerUid)
  }

  func totalUnreadCount() -> Int {
    TiebaIMStore.shared.totalUnreadCount(ownerUid: activeOwnerUid)
  }

  func ensureConversationMetadata(peerUid: Int64, peerName: String, peerPortrait: String) {
    let ownerUid = activeOwnerUid
    guard !ownerUid.isEmpty, peerUid > 0 else { return }
    TiebaIMStore.shared.ensureConversationMetadata(
      ownerUid: ownerUid,
      peerUid: peerUid,
      peerName: peerName,
      peerPortrait: peerPortrait
    )
  }

  func connectAndSyncIfNeeded(forceSync: Bool = false) {
    guard TiebaSession.isLoggedIn else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      let connected = await self.socketActor.isConnectedForCurrentAccount()
      if !connected || forceSync {
        _ = try? await self.syncNow()
      }
    }
  }

  @discardableResult
  func syncNow() async throws -> Bool {
    guard TiebaSession.isLoggedIn else {
      throw TiebaIMClientError.notLoggedIn
    }
    let changed = try await socketActor.syncMessages(activeChatPeerUid: activeChatPeerUid)
    if let openPeer = activeChatPeerUid,
      let conv = TiebaIMStore.shared.conversation(ownerUid: activeOwnerUid, peerUid: openPeer),
      conv.lastMsgId > conv.lastReadMsgId
    {
      markConversationRead(peerUid: openPeer)
    }
    postUpdate(peerUid: nil)
    backfillMissingProfilesIfNeeded()
    return changed
  }

  func sendText(
    toUid: Int64,
    peerName: String,
    peerPortrait: String,
    text: String
  ) async throws {
    guard TiebaSession.isLoggedIn else { throw TiebaIMClientError.notLoggedIn }
    guard toUid > 0 else { throw TiebaIMClientError.invalidPeer }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw TiebaIMClientError.emptyContent }

    let ownerUid = activeOwnerUid
    let senderUid = Int64(ownerUid) ?? 0
    let recordId = TiebaIMStore.shared.nextRecordId(ownerUid: ownerUid, peerUid: toUid)
    let optimistic = TiebaIMStore.shared.insertOptimisticMessage(
      ownerUid: ownerUid,
      peerUid: toUid,
      peerName: peerName,
      peerPortrait: peerPortrait,
      senderUid: senderUid,
      recordId: recordId,
      msgType: 1,
      rawContent: trimmed,
      displayText: trimmed
    )
    postUpdate(peerUid: toUid)

    do {
      let result = try await socketActor.sendPersonalMessage(
        toUid: toUid,
        msgType: 1,
        content: trimmed,
        recordId: recordId
      )
      TiebaIMStore.shared.markOptimisticSent(
        localId: optimistic.localId,
        ownerUid: ownerUid,
        peerUid: toUid,
        msgId: result.msgId,
        recordId: result.recordId
      )
      postUpdate(peerUid: toUid)
    } catch {
      TiebaIMStore.shared.markOptimisticFailed(
        localId: optimistic.localId,
        errorMessage: error.localizedDescription
      )
      postUpdate(peerUid: toUid)
      throw error
    }
  }

  /// 上传图片到贴吧图床后以 `msgType = 2` + 官方 JSON 数组格式发送私信图片。
  func sendImage(
    toUid: Int64,
    peerName: String,
    peerPortrait: String,
    fileUri: String
  ) async throws {
    guard TiebaSession.isLoggedIn else { throw TiebaIMClientError.notLoggedIn }
    guard toUid > 0 else { throw TiebaIMClientError.invalidPeer }

    let ownerUid = activeOwnerUid
    let senderUid = Int64(ownerUid) ?? 0
    let recordId = TiebaIMStore.shared.nextRecordId(ownerUid: ownerUid, peerUid: toUid)
    let localSize = localImagePixelSize(fileUri: fileUri)

    let optimistic = TiebaIMStore.shared.insertOptimisticMessage(
      ownerUid: ownerUid,
      peerUid: toUid,
      peerName: peerName,
      peerPortrait: peerPortrait,
      senderUid: senderUid,
      recordId: recordId,
      msgType: 2,
      rawContent: "",
      displayText: "",
      localImageUri: fileUri,
      imageWidth: localSize.width,
      imageHeight: localSize.height
    )
    postUpdate(peerUid: toUid)

    try await deliverImageMessage(
      localId: optimistic.localId,
      ownerUid: ownerUid,
      toUid: toUid,
      fileUri: fileUri,
      existingRawContent: "",
      existingSmallURL: "",
      existingBigURL: "",
      existingWidth: localSize.width,
      existingHeight: localSize.height,
      recordId: recordId
    )
  }

  /// 重试失败的文本或图片私信。
  func retryFailedMessage(_ message: TiebaDMMessage) async throws {
    guard TiebaSession.isLoggedIn else { throw TiebaIMClientError.notLoggedIn }
    let ownerUid = activeOwnerUid
    let recordId = TiebaIMStore.shared.nextRecordId(ownerUid: ownerUid, peerUid: message.peerUid)
    TiebaIMStore.shared.markOptimisticSending(localId: message.localId, recordId: recordId)
    postUpdate(peerUid: message.peerUid)

    if message.isImage {
      try await deliverImageMessage(
        localId: message.localId,
        ownerUid: ownerUid,
        toUid: message.peerUid,
        fileUri: message.localImageUri,
        existingRawContent: message.rawContent,
        existingSmallURL: message.imageURL,
        existingBigURL: message.bigImageURL,
        existingWidth: message.imageWidth,
        existingHeight: message.imageHeight,
        recordId: recordId
      )
    } else {
      do {
        let result = try await socketActor.sendPersonalMessage(
          toUid: message.peerUid,
          msgType: 1,
          content: message.rawContent.isEmpty ? message.displayText : message.rawContent,
          recordId: recordId
        )
        TiebaIMStore.shared.markOptimisticSent(
          localId: message.localId,
          ownerUid: ownerUid,
          peerUid: message.peerUid,
          msgId: result.msgId,
          recordId: result.recordId
        )
        postUpdate(peerUid: message.peerUid)
      } catch {
        TiebaIMStore.shared.markOptimisticFailed(
          localId: message.localId,
          errorMessage: error.localizedDescription
        )
        postUpdate(peerUid: message.peerUid)
        throw error
      }
    }
  }

  private func deliverImageMessage(
    localId: String,
    ownerUid: String,
    toUid: Int64,
    fileUri: String,
    existingRawContent: String,
    existingSmallURL: String,
    existingBigURL: String,
    existingWidth: Int,
    existingHeight: Int,
    recordId: Int64
  ) async throws {
    do {
      let jsonContent: String
      let smallURL: String
      let bigURL: String
      let width: Int
      let height: Int

      if !existingRawContent.isEmpty && !existingBigURL.isEmpty {
        jsonContent = existingRawContent
        smallURL = existingSmallURL.isEmpty ? existingBigURL : existingSmallURL
        bigURL = existingBigURL
        width = max(existingWidth, 1)
        height = max(existingHeight, 1)
      } else {
        let uploaded = try await TiebaImageUploadAPI.upload(fileUri: fileUri, forumId: "")
        smallURL = uploaded.smallURL
        bigURL = uploaded.bigURL
        width = uploaded.width
        height = uploaded.height
        jsonContent = TiebaIMContentParser.encodeImageContent(
          smallURL: smallURL,
          bigURL: bigURL,
          width: width,
          height: height
        )
      }

      let result = try await socketActor.sendPersonalMessage(
        toUid: toUid,
        msgType: 2,
        content: jsonContent,
        recordId: recordId
      )
      TiebaIMStore.shared.markOptimisticSent(
        localId: localId,
        ownerUid: ownerUid,
        peerUid: toUid,
        msgId: result.msgId,
        recordId: result.recordId,
        rawContent: jsonContent,
        imageURL: smallURL,
        bigImageURL: bigURL,
        width: width,
        height: height
      )
      postUpdate(peerUid: toUid)
    } catch {
      TiebaIMStore.shared.markOptimisticFailed(
        localId: localId,
        errorMessage: error.localizedDescription
      )
      postUpdate(peerUid: toUid)
      throw error
    }
  }

  func markConversationRead(peerUid: Int64) {
    let ownerUid = activeOwnerUid
    guard !ownerUid.isEmpty, peerUid > 0 else { return }
    let lastMsgId = TiebaIMStore.shared.markConversationRead(ownerUid: ownerUid, peerUid: peerUid)
    postUpdate(peerUid: peerUid)
    if lastMsgId > 0 {
      Task {
        await self.socketActor.markReadOnServer(peerUid: peerUid, msgId: lastMsgId)
      }
    }
  }

  /// 一键已读：清空当前账号全部未读私信红点并向服务端补发已读回执（CMD 205006）。
  func markAllConversationsRead() {
    let ownerUid = activeOwnerUid
    guard !ownerUid.isEmpty else { return }
    let unreadConvs = TiebaIMStore.shared.conversations(ownerUid: ownerUid).filter { $0.unreadCount > 0 }
    var receipts: [(peerUid: Int64, msgId: Int64)] = []
    for conv in unreadConvs {
      let lastMsgId = TiebaIMStore.shared.markConversationRead(ownerUid: ownerUid, peerUid: conv.peerUid)
      if lastMsgId > 0 {
        receipts.append((conv.peerUid, lastMsgId))
      }
    }
    postUpdate(peerUid: nil)
    if !receipts.isEmpty {
      Task {
        for item in receipts {
          await self.socketActor.markReadOnServer(peerUid: item.peerUid, msgId: item.msgId)
        }
      }
    }
  }

  func deleteConversation(peerUid: Int64) {
    let ownerUid = activeOwnerUid
    guard !ownerUid.isEmpty, peerUid > 0 else { return }
    TiebaIMStore.shared.deleteConversation(ownerUid: ownerUid, peerUid: peerUid)
    postUpdate(peerUid: nil)
  }

  func disconnect() {
    reconnectTask?.cancel()
    reconnectTask = nil
    Task { await socketActor.disconnect() }
  }

  // MARK: - 补齐对端昵称与头像

  private func backfillMissingProfilesIfNeeded() {
    let ownerUid = activeOwnerUid
    guard !ownerUid.isEmpty else { return }
    let missing = TiebaIMStore.shared.peerUidsNeedingProfileBackfill(ownerUid: ownerUid)
    for peerUid in missing where !backfillInFlight.contains(peerUid) {
      backfillInFlight.insert(peerUid)
      Task { @MainActor [weak self] in
        defer { self?.backfillInFlight.remove(peerUid) }
        guard let profile = try? await TiebaProfileAPI.profile(uid: String(peerUid)) else { return }
        let name = profile.displayName
        let portrait = profile.portrait
        guard !name.isEmpty || !portrait.isEmpty else { return }
        TiebaIMStore.shared.ensureConversationMetadata(
          ownerUid: ownerUid,
          peerUid: peerUid,
          peerName: name,
          peerPortrait: portrait
        )
        self?.postUpdate(peerUid: peerUid)
      }
    }
  }

  private func postUpdate(peerUid: Int64?) {
    var userInfo: [String: Any] = [:]
    if let peerUid { userInfo["peerUid"] = peerUid }
    NotificationCenter.default.post(
      name: Self.didUpdateNotification,
      object: self,
      userInfo: userInfo.isEmpty ? nil : userInfo
    )
    syncCombinedTabBadge()
  }

  /// 将私信未读数合并计入「消息」tab 角标。
  private func syncCombinedTabBadge() {
    let uid = activeOwnerUid
    guard !uid.isEmpty else { return }
    let notifTotal = (TiebaBackgroundSync.shared.getNotificationCounts(uid: uid)?["total"] as? Int) ?? 0
    let dmUnread = TiebaIMStore.shared.totalUnreadCount(ownerUid: uid)
    let total = notifTotal + dmUnread
    TiebaAppHooks.setTabBadge(
      index: TiebaTabIndex.notifications,
      text: total > 99 ? "99+" : (total > 0 ? String(total) : "")
    )
  }

  private func localImagePixelSize(fileUri: String) -> (width: Int, height: Int) {
    let url: URL
    if fileUri.hasPrefix("file://"), let parsed = URL(string: fileUri) {
      url = parsed
    } else if fileUri.hasPrefix("file://") {
      url = URL(fileURLWithPath: String(fileUri.dropFirst("file://".count)))
    } else {
      url = URL(fileURLWithPath: fileUri)
    }
    guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
      return (800, 800)
    }
    let width = Int((image.size.width * image.scale).rounded())
    let height = Int((image.size.height * image.scale).rounded())
    return (max(width, 1), max(height, 1))
  }
}

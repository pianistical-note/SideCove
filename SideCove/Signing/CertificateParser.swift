//
//  CertificateParser.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Foundation
import Security

enum CertificateParserError: LocalizedError {
    case invalidMobileProvisionFormat
    case mobileProvisionDecodeFailed(String)
    case incorrectPKCS12Password
    case invalidPKCS12Format(OSStatus)
    case missingIdentityInPKCS12
    case invalidX509Certificate
    case ocspUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidMobileProvisionFormat:
            "The selected file does not contain a valid embedded .mobileprovision property list."
        case .mobileProvisionDecodeFailed(let detail):
            "Could not decode provisioning profile: \(detail)"
        case .incorrectPKCS12Password:
            "Incorrect .p12 certificate password."
        case .invalidPKCS12Format(let status):
            "Could not open .p12 file (Security status \(status)). Verify the file is a valid PKCS#12 archive."
        case .missingIdentityInPKCS12:
            "The .p12 file does not contain a signing certificate with a private key."
        case .invalidX509Certificate:
            "Could not parse the X.509 signing certificate inside the .p12 archive."
        case .ocspUnavailable(let detail):
            detail
        }
    }
}

/// Parses `.mobileprovision` CMS containers, `.p12` PKCS#12 archives, X.509 DER certificates,
/// and performs RFC 6960 OCSP revocation checks against Apple's OCSP responder (`ocsp.apple.com`).
nonisolated enum CertificateParser {
    // MARK: - .mobileprovision Parsing

    static func parseMobileProvision(data: Data) throws -> ParsedMobileProvision {
        let startMarker = Data("<?xml".utf8)
        let fallbackStartMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)

        let lowerBound: Data.Index
        if let xmlStart = data.range(of: startMarker) {
            lowerBound = xmlStart.lowerBound
        } else if let plistStart = data.range(of: fallbackStartMarker) {
            lowerBound = plistStart.lowerBound
        } else {
            throw CertificateParserError.invalidMobileProvisionFormat
        }

        guard let endRange = data.range(of: endMarker, in: lowerBound..<data.endIndex) else {
            throw CertificateParserError.invalidMobileProvisionFormat
        }

        let plistData = data.subdata(in: lowerBound..<endRange.upperBound)

        let rawObject: Any
        do {
            rawObject = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        } catch {
            throw CertificateParserError.mobileProvisionDecodeFailed(error.localizedDescription)
        }

        guard let dict = rawObject as? [String: Any] else {
            throw CertificateParserError.invalidMobileProvisionFormat
        }

        let name = (dict["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let uuid = (dict["UUID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? UUID().uuidString
        let appIDName = (dict["AppIDName"] as? String) ?? name ?? "Unknown App ID"
        let teamName = (dict["TeamName"] as? String) ?? "Unknown Team"
        let teamIdentifiers = (dict["TeamIdentifier"] as? [String]) ?? []
        let appIDPrefixes = (dict["ApplicationIdentifierPrefix"] as? [String]) ?? []
        let teamID = teamIdentifiers.first ?? appIDPrefixes.first ?? "—"
        let creationDate = dict["CreationDate"] as? Date
        guard let expirationDate = dict["ExpirationDate"] as? Date else {
            throw CertificateParserError.mobileProvisionDecodeFailed("Missing ExpirationDate in profile.")
        }

        let provisionsAllDevices = (dict["ProvisionsAllDevices"] as? Bool) ?? false
        let provisionedDevices = (dict["ProvisionedDevices"] as? [String]) ?? []
        let developerCertificates = (dict["DeveloperCertificates"] as? [Data]) ?? []
        let entitlements = (dict["Entitlements"] as? [String: Any]) ?? [:]
        let getTaskAllow = (entitlements["get-task-allow"] as? Bool) ?? false
        let ppqCheck = (dict["PPQCheck"] as? Bool) ?? false

        return ParsedMobileProvision(
            name: (name?.isEmpty == false ? name! : appIDName),
            uuid: uuid,
            appIDName: appIDName,
            teamName: teamName,
            teamID: teamID,
            applicationIdentifierPrefix: appIDPrefixes,
            creationDate: creationDate,
            expirationDate: expirationDate,
            provisionsAllDevices: provisionsAllDevices,
            provisionedDevices: provisionedDevices,
            developerCertificates: developerCertificates,
            getTaskAllow: getTaskAllow,
            ppqCheck: ppqCheck
        )
    }

    // MARK: - .p12 PKCS#12 Parsing

    static func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: password
        ]
        var rawItems: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)

        if status == errSecAuthFailed {
            throw CertificateParserError.incorrectPKCS12Password
        }
        guard status == errSecSuccess else {
            throw CertificateParserError.invalidPKCS12Format(status)
        }

        guard let items = rawItems as? [[String: Any]], !items.isEmpty else {
            throw CertificateParserError.missingIdentityInPKCS12
        }

        var extractedCert: SecCertificate?
        var chainDER: [Data] = []

        for item in items {
            if extractedCert == nil,
               let identityRef = item[kSecImportItemIdentity as String] {
                let identity = identityRef as! SecIdentity
                var cert: SecCertificate?
                if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess {
                    extractedCert = cert
                }
            }

            if let certChain = item[kSecImportItemCertChain as String] as? [SecCertificate] {
                for cert in certChain {
                    let der = SecCertificateCopyData(cert) as Data
                    if !chainDER.contains(der) {
                        chainDER.append(der)
                    }
                }
            }
        }

        guard let leafSecCert = extractedCert else {
            throw CertificateParserError.missingIdentityInPKCS12
        }

        let leafDER = SecCertificateCopyData(leafSecCert) as Data
        if !chainDER.contains(leafDER) {
            chainDER.insert(leafDER, at: 0)
        }

        let leafInfo = try parseX509Certificate(der: leafDER, fallbackSecCert: leafSecCert)
        return ParsedPKCS12Identity(leafCertificate: leafInfo, certificateChainDER: chainDER)
    }

    static func sha256Fingerprint(of der: Data) -> String {
        SHA256.hash(data: der)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
    }

    static func certificateMatchesProfile(
        leafDER: Data,
        profile: ParsedMobileProvision
    ) -> Bool {
        if profile.developerCertificates.contains(leafDER) {
            return true
        }
        let leafDigest = Data(SHA256.hash(data: leafDER))
        return profile.developerCertificates.contains { certDER in
            Data(SHA256.hash(data: certDER)) == leafDigest
        }
    }

    // MARK: - X.509 DER Parsing

    static func parseX509Certificate(
        der: Data,
        fallbackSecCert: SecCertificate? = nil
    ) throws -> X509CertificateInfo {
        guard let root = ASN1Parser.parseNode(from: der),
              root.tag == 0x30,
              let tbsCert = root.children.first,
              tbsCert.tag == 0x30
        else {
            throw CertificateParserError.invalidX509Certificate
        }

        var cursor = 0
        let fields = tbsCert.children

        // Optional explicit version [0]
        if cursor < fields.count, fields[cursor].tag == 0xA0 {
            cursor += 1
        }

        guard cursor + 5 < fields.count else {
            throw CertificateParserError.invalidX509Certificate
        }

        let serialNode = fields[cursor]
        let serialBytes = serialNode.value
        let serialHex = serialBytes
            .drop(while: { $0 == 0x00 && serialBytes.count > 1 })
            .map { String(format: "%02X", $0) }
            .joined()
        cursor += 1 // serialNumber
        cursor += 1 // signature algorithm

        let issuerNode = fields[cursor]
        let issuerNames = extractDistinguishedNameAttributes(from: issuerNode)
        cursor += 1

        let validityNode = fields[cursor]
        let notBefore = validityNode.children.first.flatMap(parseASN1Date)
        let notAfter = validityNode.children.dropFirst().first.flatMap(parseASN1Date)
        cursor += 1

        let subjectNode = fields[cursor]
        let subjectNames = extractDistinguishedNameAttributes(from: subjectNode)
        cursor += 1

        let spkiNode = fields[cursor]
        let subjectPublicKeyBytes = extractPublicKeyBitStringBytes(from: spkiNode)
        cursor += 1

        var ocspURL: String?
        var caIssuersURL: String?

        while cursor < fields.count {
            let field = fields[cursor]
            if field.tag == 0xA3, let extensionsSeq = field.children.first {
                let aia = extractAIAURLs(from: extensionsSeq)
                ocspURL = aia.ocspURL
                caIssuersURL = aia.caIssuersURL
            }
            cursor += 1
        }

        let fallbackSummary: String? = fallbackSecCert.flatMap {
            SecCertificateCopySubjectSummary($0) as String?
        }

        let commonName = subjectNames["CN"] ?? fallbackSummary ?? "Signing Certificate"
        let issuerCN = issuerNames["CN"] ?? issuerNames["O"] ?? "Apple Worldwide Developer Relations"
        let fingerprint = sha256Fingerprint(of: der)

        return X509CertificateInfo(
            derData: der,
            commonName: commonName,
            organization: subjectNames["O"],
            organizationalUnit: subjectNames["OU"],
            issuerCommonName: issuerCN,
            serialNumberHex: serialHex.isEmpty ? "00" : serialHex,
            serialNumberBytes: serialBytes,
            sha256Fingerprint: fingerprint,
            notBefore: notBefore,
            notAfter: notAfter,
            ocspURL: ocspURL,
            caIssuersURL: caIssuersURL,
            subjectDER: subjectNode.rawDER,
            subjectPublicKeyBytes: subjectPublicKeyBytes
        )
    }

    // MARK: - Live RFC 6960 OCSP Revocation Check

    static func checkOCSP(
        leaf: X509CertificateInfo,
        chainDER: [Data]
    ) async -> OCSPStatus {
        let endpointString = leaf.ocspURL ?? "http://ocsp.apple.com/ocsp03-wwdrg3"
        guard let ocspURL = URL(string: endpointString) else {
            return .error("Invalid OCSP responder URL.")
        }

        do {
            let issuer = try await resolveIssuerCertificate(for: leaf, chainDER: chainDER)
            let requestDER = buildOCSPRequestDER(leaf: leaf, issuer: issuer)

            var request = URLRequest(url: ocspURL)
            request.httpMethod = "POST"
            request.httpBody = requestDER
            request.timeoutInterval = 15
            request.setValue("application/ocsp-request", forHTTPHeaderField: "Content-Type")
            request.setValue("application/ocsp-response", forHTTPHeaderField: "Accept")

            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return .error("OCSP responder returned HTTP \(http.statusCode).")
            }

            return parseOCSPResponseDER(data)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private static func resolveIssuerCertificate(
        for leaf: X509CertificateInfo,
        chainDER: [Data]
    ) async throws -> X509CertificateInfo {
        for candidateDER in chainDER where candidateDER != leaf.derData {
            if let candidate = try? parseX509Certificate(der: candidateDER) {
                return candidate
            }
        }

        let caURLString = leaf.caIssuersURL ?? "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer"
        guard let caURL = URL(string: caURLString) else {
            throw CertificateParserError.ocspUnavailable("Missing issuer CA certificate URL.")
        }

        var request = URLRequest(url: caURL)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CertificateParserError.ocspUnavailable("Could not download Apple WWDR issuer certificate (HTTP \(http.statusCode)).")
        }

        return try parseX509Certificate(der: data)
    }

    private static func buildOCSPRequestDER(
        leaf: X509CertificateInfo,
        issuer: X509CertificateInfo
    ) -> Data {
        let issuerNameHash = Data(Insecure.SHA1.hash(data: issuer.subjectDER))
        let issuerKeyHash = Data(Insecure.SHA1.hash(data: issuer.subjectPublicKeyBytes))

        // SHA-1 OID 1.3.14.3.2.26 + NULL
        let sha1OID = ASN1Encoder.encode(tag: 0x06, content: Data([0x2B, 0x0E, 0x03, 0x02, 0x1A]))
        let nullNode = ASN1Encoder.encode(tag: 0x05, content: Data())
        let hashAlgorithm = ASN1Encoder.sequence([sha1OID, nullNode])

        let certID = ASN1Encoder.sequence([
            hashAlgorithm,
            ASN1Encoder.encode(tag: 0x04, content: issuerNameHash),
            ASN1Encoder.encode(tag: 0x04, content: issuerKeyHash),
            ASN1Encoder.encode(tag: 0x02, content: leaf.serialNumberBytes)
        ])

        let singleRequest = ASN1Encoder.sequence([certID])
        let requestList = ASN1Encoder.sequence([singleRequest])
        let tbsRequest = ASN1Encoder.sequence([requestList])
        return ASN1Encoder.sequence([tbsRequest])
    }

    private static func parseOCSPResponseDER(_ data: Data) -> OCSPStatus {
        guard let root = ASN1Parser.parseNode(from: data),
              root.tag == 0x30,
              let statusNode = root.children.first,
              statusNode.tag == 0x0A,
              let responseStatus = statusNode.value.first
        else {
            return .error("Malformed OCSP response.")
        }

        guard responseStatus == 0 else {
            return .error("OCSP responder status code \(responseStatus).")
        }

        guard root.children.count >= 2,
              root.children[1].tag == 0xA0,
              let responseBytes = root.children[1].children.first,
              responseBytes.children.count >= 2,
              let basicResponse = ASN1Parser.parseNode(from: responseBytes.children[1].value),
              let tbsResponseData = basicResponse.children.first,
              tbsResponseData.tag == 0x30
        else {
            return .unknown
        }

        // Locate `responses` (SEQUENCE OF SingleResponse) inside tbsResponseData
        var idx = 0
        let children = tbsResponseData.children
        if idx < children.count, children[idx].tag == 0xA0 { idx += 1 } // version
        idx += 1 // responderID
        idx += 1 // producedAt

        guard idx < children.count,
              children[idx].tag == 0x30,
              let singleResponse = children[idx].children.first,
              singleResponse.children.count >= 2
        else {
            return .unknown
        }

        let certStatusNode = singleResponse.children[1]
        switch certStatusNode.tag {
        case 0x80:
            return .valid
        case 0xA1:
            let revocationDate = certStatusNode.children.first.flatMap(parseASN1Date)
            return .revoked(revocationDate)
        case 0x82:
            return .unknown
        default:
            return .unknown
        }
    }

    // MARK: - X.509 Field Helpers

    private static func extractDistinguishedNameAttributes(from nameNode: ASN1Node) -> [String: String] {
        var result: [String: String] = [:]
        for rdnSet in nameNode.children where rdnSet.tag == 0x31 {
            for attrSeq in rdnSet.children where attrSeq.tag == 0x30 && attrSeq.children.count >= 2 {
                let oidBytes = Array(attrSeq.children[0].value)
                let valueString = String(data: attrSeq.children[1].value, encoding: .utf8)
                    ?? String(data: attrSeq.children[1].value, encoding: .isoLatin1)
                guard let valueString else { continue }

                switch oidBytes {
                case [0x55, 0x04, 0x03]: // 2.5.4.3 CN
                    result["CN"] = valueString
                case [0x55, 0x04, 0x0A]: // 2.5.4.10 O
                    result["O"] = valueString
                case [0x55, 0x04, 0x0B]: // 2.5.4.11 OU
                    result["OU"] = valueString
                default:
                    break
                }
            }
        }
        return result
    }

    private static func extractPublicKeyBitStringBytes(from spkiNode: ASN1Node) -> Data {
        guard spkiNode.tag == 0x30,
              spkiNode.children.count >= 2,
              spkiNode.children[1].tag == 0x03,
              spkiNode.children[1].value.count > 1
        else {
            return Data()
        }
        // Drop the leading unused-bits count octet in ASN.1 BIT STRING
        return spkiNode.children[1].value.dropFirst()
    }

    private static func extractAIAURLs(from extensionsSeq: ASN1Node) -> (ocspURL: String?, caIssuersURL: String?) {
        let aiaOID: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x01] // 1.3.6.1.5.5.7.1.1
        let ocspOID: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01] // 1.3.6.1.5.5.7.48.1
        let caIssuersOID: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x02] // 1.3.6.1.5.5.7.48.2

        var ocspURL: String?
        var caIssuersURL: String?

        for extSeq in extensionsSeq.children where extSeq.tag == 0x30 {
            guard let oidNode = extSeq.children.first,
                  Array(oidNode.value) == aiaOID,
                  let octetNode = extSeq.children.last,
                  octetNode.tag == 0x04,
                  let aiaSeq = ASN1Parser.parseNode(from: octetNode.value)
            else {
                continue
            }

            for accessDesc in aiaSeq.children where accessDesc.tag == 0x30 && accessDesc.children.count >= 2 {
                let methodOID = Array(accessDesc.children[0].value)
                let locationNode = accessDesc.children[1]
                if locationNode.tag == 0x86,
                   let uri = String(data: locationNode.value, encoding: .ascii) {
                    if methodOID == ocspOID {
                        ocspURL = uri
                    } else if methodOID == caIssuersOID {
                        caIssuersURL = uri
                    }
                }
            }
        }

        return (ocspURL, caIssuersURL)
    }

    private static func parseASN1Date(_ node: ASN1Node) -> Date? {
        guard let raw = String(data: node.value, encoding: .ascii) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        if node.tag == 0x17 { // UTCTime (YYMMDDHHMMSSZ)
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return formatter.date(from: raw)
        } else if node.tag == 0x18 { // GeneralizedTime (YYYYMMDDHHMMSSZ)
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            return formatter.date(from: raw)
        }
        return nil
    }
}

// MARK: - Minimal ASN.1 DER Reader & Encoder

private nonisolated struct ASN1Node {
    let tag: UInt8
    let value: Data
    let rawDER: Data
    let children: [ASN1Node]
}

private nonisolated enum ASN1Parser {
    static func parseNode(from data: Data) -> ASN1Node? {
        var index = data.startIndex
        return parseNode(from: data, index: &index)
    }

    private static func parseNode(from data: Data, index: inout Data.Index) -> ASN1Node? {
        guard index < data.endIndex else { return nil }
        let nodeStart = index
        let tag = data[index]
        index = data.index(after: index)

        guard index < data.endIndex else { return nil }
        let firstLengthByte = data[index]
        index = data.index(after: index)

        let length: Int
        if firstLengthByte & 0x80 == 0 {
            length = Int(firstLengthByte)
        } else {
            let count = Int(firstLengthByte & 0x7F)
            guard count > 0, count <= 4, index + count <= data.endIndex else { return nil }
            var computed = 0
            for _ in 0..<count {
                computed = (computed << 8) | Int(data[index])
                index = data.index(after: index)
            }
            length = computed
        }

        guard length >= 0, index + length <= data.endIndex else { return nil }
        let valueEnd = data.index(index, offsetBy: length)
        let value = data.subdata(in: index..<valueEnd)
        let rawDER = data.subdata(in: nodeStart..<valueEnd)
        index = valueEnd

        let isConstructed = (tag & 0x20) != 0
        var children: [ASN1Node] = []
        if isConstructed {
            var childIndex = value.startIndex
            while childIndex < value.endIndex {
                guard let child = parseNode(from: value, index: &childIndex) else { break }
                children.append(child)
            }
        }

        return ASN1Node(tag: tag, value: value, rawDER: rawDER, children: children)
    }
}

private nonisolated enum ASN1Encoder {
    static func sequence(_ elements: [Data]) -> Data {
        var combined = Data()
        for element in elements {
            combined.append(element)
        }
        return encode(tag: 0x30, content: combined)
    }

    static func encode(tag: UInt8, content: Data) -> Data {
        var output = Data([tag])
        let length = content.count
        if length < 0x80 {
            output.append(UInt8(length))
        } else if length <= 0xFF {
            output.append(0x81)
            output.append(UInt8(length))
        } else if length <= 0xFFFF {
            output.append(0x82)
            output.append(UInt8((length >> 8) & 0xFF))
            output.append(UInt8(length & 0xFF))
        } else {
            output.append(0x83)
            output.append(UInt8((length >> 16) & 0xFF))
            output.append(UInt8((length >> 8) & 0xFF))
            output.append(UInt8(length & 0xFF))
        }
        output.append(content)
        return output
    }
}

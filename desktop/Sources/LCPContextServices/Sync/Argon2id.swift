import CArgon2
import Foundation

/// Argon2id (version 0x13) through the vendored reference implementation in `CArgon2`.
public enum Argon2id {
    public struct Parameters: Equatable, Sendable {
        public var iterations: UInt32
        public var memoryKiB: UInt32
        public var parallelism: UInt32
        public var outputLength: Int

        public init(iterations: UInt32, memoryKiB: UInt32, parallelism: UInt32, outputLength: Int) {
            self.iterations = iterations; self.memoryKiB = memoryKiB
            self.parallelism = parallelism; self.outputLength = outputLength
        }

        /// LCP Sync master key: 64 MiB, 3 iterations, one lane, 32 bytes.
        public static let sync = Parameters(iterations: 3, memoryKiB: 65_536, parallelism: 1, outputLength: 32)
    }

    public struct Failure: Error, Equatable { public let status: Int32 }

    /// Computes a raw Argon2id tag. The optional secret and associated data exist for the
    /// RFC 9106 test vector; LCP Sync itself uses only the password and salt.
    public static func hash(password: Data, salt: Data, parameters: Parameters,
                            secret: Data = Data(), associatedData: Data = Data()) throws -> Data {
        guard salt.count >= 8, salt.count <= 1_024, password.count <= 4_096, secret.count <= 1_024,
              associatedData.count <= 1_024, parameters.iterations >= 1, parameters.parallelism >= 1,
              parameters.parallelism <= 16, parameters.memoryKiB >= 8 * parameters.parallelism,
              parameters.memoryKiB <= 1_048_576, (4...1_024).contains(parameters.outputLength) else {
            throw Failure(status: Int32(ARGON2_INCORRECT_PARAMETER.rawValue))
        }
        var output = [UInt8](repeating: 0, count: parameters.outputLength)
        var passwordBytes = [UInt8](password)
        var saltBytes = [UInt8](salt)
        var secretBytes = [UInt8](secret)
        var adBytes = [UInt8](associatedData)
        defer {
            for index in passwordBytes.indices { passwordBytes[index] = 0 }
            for index in secretBytes.indices { secretBytes[index] = 0 }
        }
        let status: Int32 = output.withUnsafeMutableBufferPointer { out in
            passwordBytes.withUnsafeMutableBufferPointer { pwd in
                saltBytes.withUnsafeMutableBufferPointer { saltBuffer in
                    secretBytes.withUnsafeMutableBufferPointer { secretBuffer in
                        adBytes.withUnsafeMutableBufferPointer { adBuffer in
                            var context = argon2_context(
                                out: out.baseAddress, outlen: UInt32(out.count),
                                pwd: pwd.count == 0 ? nil : pwd.baseAddress, pwdlen: UInt32(pwd.count),
                                salt: saltBuffer.baseAddress, saltlen: UInt32(saltBuffer.count),
                                secret: secretBuffer.count == 0 ? nil : secretBuffer.baseAddress, secretlen: UInt32(secretBuffer.count),
                                ad: adBuffer.count == 0 ? nil : adBuffer.baseAddress, adlen: UInt32(adBuffer.count),
                                t_cost: parameters.iterations, m_cost: parameters.memoryKiB,
                                lanes: parameters.parallelism, threads: parameters.parallelism,
                                version: UInt32(ARGON2_VERSION_13.rawValue),
                                allocate_cbk: nil, free_cbk: nil, flags: 0)
                            return argon2_ctx(&context, Argon2_id)
                        }
                    }
                }
            }
        }
        guard status == Int32(ARGON2_OK.rawValue) else { throw Failure(status: status) }
        return Data(output)
    }
}

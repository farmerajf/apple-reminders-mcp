import Foundation

struct Config: Codable, Sendable {
    let port: Int
    let password: String

    static func load(from path: String? = nil) throws -> Config {
        let configPath = path ?? "config.json"
        let url = URL(fileURLWithPath: configPath)

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigError.fileNotFound(configPath)
        }

        let data = try Data(contentsOf: url)
        let config = try JSONDecoder().decode(Config.self, from: data)

        guard config.port > 0, config.port <= 65535 else {
            throw ConfigError.invalidPort(config.port)
        }

        guard !config.password.isEmpty else {
            throw ConfigError.missingPassword
        }

        return config
    }
}

enum ConfigError: LocalizedError {
    case fileNotFound(String)
    case invalidPort(Int)
    case missingPassword

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Config file not found: \(path). Create a config.json with {\"port\": 3031, \"password\": \"your-password\"}"
        case .invalidPort(let port):
            return "Invalid port: \(port). Must be between 1 and 65535"
        case .missingPassword:
            return "password must not be empty in config.json"
        }
    }
}

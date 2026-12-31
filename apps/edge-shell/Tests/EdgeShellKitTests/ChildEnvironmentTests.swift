import Foundation
import Testing
@testable import EdgeShellKit

@Suite struct ChildEnvironmentTests {
    private let terminalEnvironment = [
        "PATH": "/usr/bin:/bin", "HOME": "/Users/test", "USER": "test", "LOGNAME": "test",
        "SHELL": "/bin/zsh", "TMPDIR": "/var/folders/x/T/", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
        "__CF_USER_TEXT_ENCODING": "0x1F5:0:0", "SSH_AUTH_SOCK": "/private/tmp/agent.sock",
        "GITHUB_TOKEN": "ghp_secret", "AWS_SECRET_ACCESS_KEY": "aws_secret", "OPENAI_API_KEY": "sk-secret",
        "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib", "DYLD_FRAMEWORK_PATH": "/tmp", "LD_PRELOAD": "/tmp/x.so",
    ]

    @Test func keepsTheVariablesAFinderLaunchWouldHave() {
        let child = ChildEnvironment.sanitized(terminalEnvironment)
        for key in ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL",
                    "__CF_USER_TEXT_ENCODING", "SSH_AUTH_SOCK"] {
            #expect(child[key] == terminalEnvironment[key], Comment(rawValue: key))
        }
    }

    @Test func dropsSecretsAndLoaderInjectionFromTheUsersShell() {
        let child = ChildEnvironment.sanitized(terminalEnvironment)
        for key in ["GITHUB_TOKEN", "AWS_SECRET_ACCESS_KEY", "OPENAI_API_KEY",
                    "DYLD_INSERT_LIBRARIES", "DYLD_FRAMEWORK_PATH", "LD_PRELOAD"] {
            #expect(child[key] == nil, Comment(rawValue: key))
        }
    }

    @Test func keepsEveryLocaleCategoryButNotLookalikeNames() {
        let child = ChildEnvironment.sanitized(["LC_TIME": "de_DE.UTF-8", "LC_CTYPE": "UTF-8", "LCX": "no", "PATHS": "no"])
        #expect(child["LC_TIME"] == "de_DE.UTF-8")
        #expect(child["LC_CTYPE"] == "UTF-8")
        #expect(child["LCX"] == nil)
        #expect(child["PATHS"] == nil)
    }

    @Test func anEmptyEnvironmentStaysEmpty() {
        #expect(ChildEnvironment.sanitized([:]).isEmpty)
    }
}

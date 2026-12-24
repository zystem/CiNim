## D-42: the security class of a step Pod. An ordinary step stays as it was; a step of the build profile is a build Pod, which the
## admission policy of the chart (deploy/examples/build-pods/policy.yaml) lets through, and only in the two classes tested here.
import std/[unittest, json, strutils, os]
import ../../src/jobcontroller/podsec

let kaniko = buildSettings("on", "", "", "")
let rootless = buildSettings("on", "CHOWN,SETUID", "8Gi", "Localhost")

suite "D-42 the Pod of a step":
  test "an ordinary step is non-root with nothing added, and carries no build label":
    let s = podSecurity(kaniko, false)
    check s.podCtx["runAsNonRoot"].getBool and s.podCtx["runAsUser"].getInt == 1000
    check not s.containerCtx["allowPrivilegeEscalation"].getBool and s.containerCtx["capabilities"]["drop"][0].getStr == "ALL"
    check s.hostUsers and s.labels.len == 0
  test "D-48 a deploy step is an ordinary Pod in every respect of security, with the one label that the policies of a deployment select":
    let s = podSecurity(kaniko, false, deploy = true)
    check s.labels["cinim.io/profile"].getStr == "deploy" and s.hostUsers
    check s.podCtx["runAsNonRoot"].getBool and s.podCtx["runAsUser"].getInt == 1000
    check not s.containerCtx["allowPrivilegeEscalation"].getBool and s.containerCtx["capabilities"]["drop"][0].getStr == "ALL"
    check podSecurity(kaniko, false).labels.len == 0
  test "a build step on a shard without the build profile is an ordinary Pod":
    check podSecurity(buildSettings("off", "", "", ""), true).labels.len == 0
    check podSecurity(buildSettings("", "", "", ""), true).podCtx["runAsNonRoot"].getBool
  test "the Kaniko class: root of a user namespace of its own, the default seccomp profile, six capabilities":
    let s = podSecurity(kaniko, true)
    check s.labels["cinim.io/profile"].getStr == "build" and not s.hostUsers
    check s.podCtx["runAsUser"].getInt == 0 and s.podCtx["seccompProfile"]["type"].getStr == "RuntimeDefault"
    check $s.containerCtx["capabilities"]["add"] == """["CHOWN","DAC_OVERRIDE","FOWNER","SETUID","SETGID","SETFCAP"]"""
    check s.containerCtx["capabilities"]["drop"][0].getStr == "ALL"
    check s.resources["limits"]["memory"].getStr == "4Gi"
  test "the sanitize class: a build Pod of the first class with SYS_PTRACE added to the six capabilities, and the label the policy asks for":
    let s = podSecurity(kaniko, false, sanitize = true)
    check s.labels["cinim.io/profile"].getStr == "build" and s.labels["cinim.io/sanitize"].getStr == "on" and not s.hostUsers
    check s.podCtx["runAsUser"].getInt == 0 and s.podCtx["seccompProfile"]["type"].getStr == "RuntimeDefault"
    check $s.containerCtx["capabilities"]["add"] == """["CHOWN","DAC_OVERRIDE","FOWNER","SETUID","SETGID","SETFCAP","SYS_PTRACE"]"""
    check s.containerCtx["capabilities"]["drop"][0].getStr == "ALL" and not s.containerCtx.hasKey("privileged")
    check s.resources["limits"]["memory"].getStr == "4Gi"
    # the capability list is the operator's plus SYS_PTRACE, and is never added to a build Pod that did not ask for it
    check $podSecurity(buildSettings("on", "CHOWN", "", ""), false, sanitize = true).containerCtx["capabilities"]["add"] == """["CHOWN","SYS_PTRACE"]"""
    check "SYS_PTRACE" notin $podSecurity(kaniko, true).containerCtx and not podSecurity(kaniko, true).labels.hasKey("cinim.io/sanitize")
  test "the sanitize class is the first class on a shard whose builds are rootless: LeakSanitizer needs root of the user namespace":
    let s = podSecurity(rootless, false, sanitize = true)
    check s.podCtx["runAsUser"].getInt == 0 and s.podCtx["seccompProfile"]["type"].getStr == "RuntimeDefault"
    check "SYS_PTRACE" in $s.containerCtx["capabilities"]["add"] and "CHOWN" in $s.containerCtx["capabilities"]["add"]
    check s.resources["limits"]["memory"].getStr == "8Gi"
  test "a sanitize step on a shard without the build profile is an ordinary Pod: no capability, no label":
    let s = podSecurity(buildSettings("off", "", "", ""), false, sanitize = true)
    check s.labels.len == 0 and s.podCtx["runAsNonRoot"].getBool and "SYS_PTRACE" notin $s.containerCtx and s.hostUsers
  test "the rootless class: user 1000 under the Localhost profile of the cluster, still a user namespace of its own":
    let s = podSecurity(rootless, true)
    check s.labels["cinim.io/profile"].getStr == "build" and not s.hostUsers
    check s.podCtx["runAsUser"].getInt == 1000 and s.podCtx["seccompProfile"]["type"].getStr == "Localhost"
    check s.podCtx["seccompProfile"]["localhostProfile"].getStr == "profiles/cinim-userns.json"
    check s.containerCtx.len == 0 and s.resources["limits"]["memory"].getStr == "8Gi"
  test "a build Pod asks for 1Gi of ephemeral storage and may use 10Gi, or what the operator set":
    let s = podSecurity(kaniko, true)
    check s.resources["requests"]["ephemeral-storage"].getStr == "1Gi" and s.resources["limits"]["ephemeral-storage"].getStr == "10Gi"
    check podSecurity(buildSettings("on", "", "", "", "20Gi"), true).resources["limits"]["ephemeral-storage"].getStr == "20Gi"
  test "a build Pod has a CPU limit (4 cores) and a request (500m), or what the operator set; an ordinary step has none of the build's":
    let s = podSecurity(kaniko, true)
    check s.resources["requests"]["cpu"].getStr == "500m" and s.resources["limits"]["cpu"].getStr == "4"
    let o = podSecurity(buildSettings("on", "", "", "", "", "1", "2"), true)
    check o.resources["requests"]["cpu"].getStr == "1" and o.resources["limits"]["cpu"].getStr == "2"
    check not podSecurity(kaniko, false).resources["limits"].hasKey("cpu")
  test "the operator's capabilities and memory limit are used by the Kaniko class":
    let s = podSecurity(buildSettings("on", "CHOWN,SETUID", "2Gi", "RuntimeDefault"), true)
    check $s.containerCtx["capabilities"]["add"] == """["CHOWN","SETUID"]""" and s.resources["limits"]["memory"].getStr == "2Gi"

suite "the admission policy holds the sanitize class to its limits":
  let rules = proc (path: string): string =
    ## the rules of a policy: from `variables:` to the end of the policy object (the binding after it is not a rule)
    let text = readFile(currentSourcePath().parentDir.parentDir.parentDir / path)
    let a = text.find("\n  variables:")
    let b = text.find("\n---", a)
    doAssert a > 0 and b > a, path
    text[a ..< b]
  let chart = rules("deploy/charts/cinim-shard/templates/build-pod-policy.yaml")
  let example = rules("deploy/examples/build-pods/policy.yaml")
  test "the chart and the example hold the same rules (the chart's is the one that runs, the example is the one to try by hand)":
    check chart == example
  test "SYS_PTRACE is allowed only to a build Pod with the sanitize label, and the label is the one the controller sets":
    check "variables.isSanitize && x == 'SYS_PTRACE'" in chart
    check chart.count("SYS_PTRACE") == 3        # the comment above the floor rules, the rule and its message
    check "'cinim.io/sanitize'] == 'on'" in chart and "variables.isBuild && has(object.metadata.labels)" in chart
    check podSecurity(buildSettings("on", "", "", ""), false, sanitize = true).labels[sanitizeLabel].getStr == "on" and sanitizeCap == "SYS_PTRACE"
  test "every Pod is held to what baseline forbids, for a cluster that exempts the controller from Pod Security":
    for word in ["hostNetwork", "hostPID", "hostIPC", "privileged", "hostPort", "procMount", "hostPath"]: check word in chart

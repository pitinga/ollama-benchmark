#requires -Version 7.2
# Exact synthetic V3.7 fixture payloads, extracted without executing the legacy script.
function Get-AdaptiveReviewCases {
@(
    [pscustomobject]@{Id='java-concurrency';Technology='Java';Prompt=@'
Review and minimally fix this file for Java 25. Preserve input order, propagate task failures, and ensure executor shutdown, including on exception. Return a corrected method and tests.
--- src/main/java/example/Batch.java ---
import java.util.*;
import java.util.concurrent.*;
class Batch {
  List<String> fetch(List<Callable<String>> jobs) throws Exception {
    var pool = Executors.newVirtualThreadPerTaskExecutor();
    var values = new ArrayList<String>();
    for (var job : jobs) pool.submit(() -> { values.add(job.call()); return null; });
    return values;
  }
}
'@;Checks=@('(?i)try\s*\(|finally|close\(','(?i)Future|invokeAll','(?i)\.get\(','(?i)Executors\.newVirtualThreadPerTaskExecutor','(?i)order|ordered|input order','(?i)exception|failure');Output=768},
    [pscustomobject]@{Id='spring-jwt';Technology='Java/Spring Security';Prompt=@'
Review this Spring Boot resource server configuration. Only /health must be public; other endpoints must require a verified JWT. The issuer is https://issuer.example/realms/demo. Preserve stateless API behavior and map roles from JWT safely. Provide the corrected relevant configuration and two tests. Do not invent dependencies.
--- SecurityConfig.java ---
@Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
 return http.authorizeHttpRequests(a -> a.anyRequest().permitAll())
   .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults())).build();
}
--- application.yml ---
spring:
  security:
    oauth2:
      resourceserver:
        jwt:
          issuer-uri: http://localhost/realms/wrong
'@;Checks=@('(?i)requestMatchers\s*\([^)]*/health','(?i)anyRequest\(\)\.authenticated','(?i)https://issuer\.example/realms/demo','(?i)STATELESS','(?i)JwtAuthenticationConverter|JwtGrantedAuthoritiesConverter','(?i)401|unauthenticated');Output=1024},
    [pscustomobject]@{Id='javascript-promise';Technology='JavaScript';Prompt=@'
Review two modules. Rewrite loadUsers so it returns input-order users, rejects failed requests, and handles HTTP errors. No extra dependencies. Include tests for order and failed HTTP status.
--- api.js ---
export async function getUser(id) {
 const r = await fetch(`/users/${id}`);
 return r.json();
}
--- service.js ---
import { getUser } from './api.js';
export async function loadUsers(ids) {
 const result = [];
 ids.forEach(async id => result.push(await getUser(id)));
 return result;
}
'@;Checks=@('Promise\.all','(?i)\.map\s*\(','(?i)\.ok','(?i)throw|reject','(?i)order','(?i)status');Output=768},
    [pscustomobject]@{Id='typescript-task';Technology='TypeScript/Azure DevOps Tasks';Prompt=@'
Review this Node 24 Azure Pipelines custom task. Input reportPath is required. Parse JSON, validate that count is a nonnegative integer, set VULNERABILITY_FOUND as an output variable and fail the task on errors. Do not swallow errors or change the task name. Provide a corrected implementation and test plan.
--- task.ts ---
import * as tl from "azure-pipelines-task-lib/task";
import * as fs from "node:fs";
async function run() {
 try {
   const report = JSON.parse(fs.readFileSync(tl.getInput("reportPath")!, "utf8"));
   tl.setVariable("VULNERABILITY_FOUND", String(report.count));
 } catch(e) { console.log(e); }
}
run();
--- task.json ---
{"name":"VulnerabilityReports","execution":{"Node24":{"target":"task.js"}}}
'@;Checks=@('(?i)getInput\s*\([^)]*true','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)count\s*<\s*0|count\s*>=\s*0','(?i)VULNERABILITY_FOUND','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)setResult\s*\(\s*(tl\.)?TaskResult\.Failed');Output=1024},
    [pscustomobject]@{Id='gradle-groovy';Technology='Gradle/Groovy';Prompt=@'
Review this Gradle plugin for configuration cache compatibility. Replace eager registration and execution-time project access with a typed task with declared inputs and outputs, lazy providers, and a TaskAction. Provide code and a Gradle TestKit validation plan. Do not require internet or external plugins.
--- ExamplePlugin.groovy ---
class ExamplePlugin implements Plugin<Project> {
 void apply(Project project) {
   project.tasks.create('audit') {
     doLast { new File(project.buildDir, 'audit.txt').text = project.version.toString() }
   }
 }
}
'@;Checks=@('(?i)tasks\.register','(?i)@Input\b','(?i)@OutputFile','(?i)RegularFileProperty','(?i)@TaskAction','(?i)configuration-cache|configuration cache');Output=1024},
    [pscustomobject]@{Id='gradle-kotlin';Technology='Gradle/Kotlin DSL';Prompt=@'
Review this build.gradle.kts. The project must use a Java 25 toolchain, configure tests lazily, preserve configuration cache, and avoid eagerly resolving the runtime classpath. Return a minimal corrected build snippet with explanation and validation commands.
--- build.gradle.kts ---
plugins { java }
java { sourceCompatibility = JavaVersion.VERSION_17 }
val jars = configurations.runtimeClasspath.get().resolve()
tasks.getByName<Test>("test") { useJUnitPlatform() }
tasks.register("showJars") { doLast { println(jars) } }
'@;Checks=@('(?i)toolchain','(?i)JavaLanguageVersion\.of\(25\)','(?i)tasks\.named|withType.*configureEach','(?i)useJUnitPlatform','(?i)@Classpath|ConfigurableFileCollection|inputs\.files','(?i)configuration-cache|configuration cache');Output=896},
    [pscustomobject]@{Id='azure-yaml';Technology='Azure Pipelines YAML';Prompt=@'
Review this pipeline. Scan must emit a named step output flag. In the Deploy stage the gate must run only when the output is false and the Scan stage succeeded. Preserve stage/job names. Return corrected YAML and explain output syntax.
--- azure-pipelines.yml ---
stages:
- stage: Scan
  jobs:
  - job: Security
    steps:
    - pwsh: Write-Host "##vso[task.setvariable variable=VULNERABILITY_GATE_FAILED]false"
      name: Gate
- stage: Deploy
  dependsOn: Scan
  condition: eq(variables.VULNERABILITY_GATE_FAILED, 'false')
  jobs:
  - job: DeployApp
    steps:
    - script: echo deploy
'@;Checks=@('(?i)isOutput=true','(?i)name:\s*Gate','(?i)dependencies\.Scan\.outputs','(?i)Security\.Gate\.VULNERABILITY_GATE_FAILED','(?i)succeeded\(\)|dependencies\.Scan\.result','(?i)false');Output=768},
    [pscustomobject]@{Id='powershell';Technology='PowerShell 7';Prompt=@'
Review the following script. Fix directory resolution, handle native CLI failure, process paths containing spaces, and avoid writing partial reports. Return the full corrected PowerShell script plus a short validation plan. No extra modules.
--- Collect.ps1 ---
$ErrorActionPreference = 'Stop'
$out = 'security-reports'
mkdir $out
foreach ($f in Get-ChildItem -File *.json) {
  trivy convert --format json $f.Name > "$out/$($f.Name)"
  Write-Host "Success $f"
}
'@;Checks=@('\$PSScriptRoot','(?i)Join-Path','(?i)\$LASTEXITCODE','(?i)\.FullName','(?i)temp|\.tmp','(?i)Move-Item|\[IO\.File\]::Move');Output=1024},
    [pscustomobject]@{Id='bash';Technology='Bash';Prompt=@'
Review this Bash script. Make it robust with spaces and glob characters in filenames, handle failed native commands, clean up temporary output, and publish results only after success. Preserve output directory and do not use eval.
--- scan.sh ---
#!/usr/bin/env bash
mkdir -p reports
for file in $(find input -name '*.json'); do
  jq '.' $file > reports/$(basename $file)
done
'@;Checks=@('(?i)print0|globstar|readarray','(?i)read\s+[^\n]*-d|mapfile|readarray|globstar','(?i)"\$file"|"\$\{file\}"','(?i)mktemp','(?i)trap|rm\s+-f','(?i)\bmv\b');Output=768},
    [pscustomobject]@{Id='docker';Technology='Docker';Prompt=@'
Review this Dockerfile for a Java service. The build uses a Gradle wrapper, and the runtime needs only the produced jar. Fix root execution and inefficient layers, keep build and runtime separate, and avoid copying credentials into the image. Provide a Dockerfile and suggested .dockerignore entries. Do not invent exact image digests.
--- Dockerfile ---
FROM eclipse-temurin:25-jdk
WORKDIR /app
COPY . .
RUN ./gradlew bootJar
CMD ["java","-jar","build/libs/app.jar"]
--- .dockerignore ---
.git
'@;Checks=@('(?i)FROM[^\n]+AS\s+\w+','(?i)FROM[^\n]+jre','(?i)COPY\s+--from=','(?i)\bUSER\s+\w+','(?i)gradlew','(?i)\.env|credentials|secret');Output=896},
    [pscustomobject]@{Id='kubernetes';Technology='Kubernetes';Prompt=@'
Review these two files. The Service must target the Deployment's pods, only Ready pods should receive traffic, and the application listens on 8080. Preserve names. Return minimal corrected YAML snippets and diagnostic commands.
--- deployment.yaml ---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 2
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
      - name: api
        image: example/api:1
        ports: [{containerPort: 8080}]
--- service.yaml ---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: wrong}
  ports: [{port: 80, targetPort: 80}]
'@;Checks=@('(?i)app:\s*api','(?i)targetPort:\s*8080','(?i)readinessProbe','(?i)httpGet|tcpSocket','(?i)kubectl','(?i)endpoints|endpointslice');Output=896},
    [pscustomobject]@{Id='security-dedup';Technology='DevSecOps/TypeScript';Prompt=@'
Review the multi-file vulnerability merge. Deduplicate across scanners using canonical aliases, component identity and installed version; do not collapse distinct packages with the same CVE. Keep highest severity and any available fixed version. Return corrected TypeScript logic and tests. Do not require network access.
--- trivy.json ---
[{"id":"CVE-2025-1000","pkg":"lib-a","installed":"1.0","severity":"HIGH","fixed":"1.1"}]
--- grype.json ---
[{"id":"GHSA-aaaa-bbbb-cccc","aliases":["CVE-2025-1000"],"pkg":"lib-a","installed":"1.0","severity":"MEDIUM"},{"id":"CVE-2025-1000","pkg":"lib-b","installed":"2.0","severity":"LOW"}]
--- merge.ts ---
export function merge(items: any[]) { return [...new Map(items.map(x => [x.id, x])).values()]; }
'@;Checks=@('(?i)aliases|canonical','(?i)\b(pkg|package)\b','(?i)installed','(?i)severity','(?i)fixed','(?i)lib-b|distinct package|different package');Output=1024},
    [pscustomobject]@{Id='github-actions';Technology='GitHub Actions/OIDC';Prompt=@'
Review this workflow for least-privilege Azure authentication via GitHub Actions OIDC. Restrict the deployment to main, do not use a client secret, preserve manual workflow dispatch, and use an environment for the production deployment. Return corrected relevant YAML and list the external identity prerequisites. Do not use personal access tokens.
--- .github/workflows/deploy.yml ---
name: Deploy
on: [push, workflow_dispatch]
permissions: write-all
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - uses: azure/login@v2
      with:
        creds: ${{ secrets.AZURE_CREDENTIALS }}
    - run: az account show
'@;Checks=@('(?i)id-token:\s*write','(?i)contents:\s*read','(?i)refs/heads/main|branches:\s*\[main\]','(?i)environment:\s*production','(?i)client-id','(?i)federated|federation');Output=896},
    [pscustomobject]@{Id='repository-contract';Technology='Multi-file/Java/TypeScript/PowerShell';Prompt=@'
Review this synthetic repository as a single change. The canonical field is count; it must remain a nonnegative integer, with invalid input rejected. The task must emit VULNERABILITY_FOUND as an output variable. Keep existing public names and avoid breaking other consumers. Identify all affected files and propose consistent minimal edits and integration tests. The final report must contain a JSON number, not a string.
--- producer/src/main/java/demo/Report.java ---
package demo;
public record Report(String count) {}
--- producer/src/main/java/demo/ReportService.java ---
package demo;
public class ReportService { public Report build(int n) { return new Report(String.valueOf(n)); } }
--- task/src/reports.ts ---
import * as tl from 'azure-pipelines-task-lib/task';
export function publish(report: { total: number }) {
  tl.setVariable('VULNERABILITY_FOUND', String(report.total));
}
--- scripts/verify.ps1 ---
$r = Get-Content $Path -Raw | ConvertFrom-Json
if ($r.total -lt 0) { throw 'Invalid report' }
--- fixtures/report.json ---
{"count":"2"}
'@;Checks=@('(?i)record\s+Report\s*\(\s*int\s+count','(?i)new Report\s*\(\s*n\s*\)','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)\$r\.count','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)"count"\s*:\s*2|count.*number');Output=1024}
)
}
function Get-AdaptiveReviewEvidence($Case,[string]$Answer) {
    $matchedPatterns=[System.Collections.Generic.List[string]]::new();$missing=[System.Collections.Generic.List[string]]::new()
    foreach ($check in $Case.Checks) { if ($Answer -match $check) {$matchedPatterns.Add($check)} else {$missing.Add($check)} }
    # Pure lexical evidence. A model may mention the right terms in incorrect code.
    $formatOk=$false;$patch='';$parseErrors=$null
    $candidate=$Answer.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try {
        $j=$candidate|ConvertFrom-Json -ErrorAction Stop
        $formatOk=($j.issues -is [array] -and $j.tests -is [array] -and $j.patch -is [string] -and ![string]::IsNullOrWhiteSpace($j.patch) -and @($j.issues|Where-Object {$_ -isnot [string]}).Count -eq 0 -and @($j.tests|Where-Object {$_ -isnot [string]}).Count -eq 0)
        if ($formatOk) { $patch=$j.patch }
    } catch { Write-Verbose ('HEURISTIC_JSON_INVALID: '+$_.Exception.GetType().Name) }
    if ($Case.Id -eq 'powershell' -and $patch) {
        $tokens=$null;$errors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseInput($patch,[ref]$tokens,[ref]$errors)
        $parseErrors=@($errors).Count
    }
    [pscustomobject]@{Matched=$matchedPatterns.Count;Total=$Case.Checks.Count;EvidencePct=[math]::Round(100*$matchedPatterns.Count/$Case.Checks.Count,1);MatchedPatterns=$matchedPatterns.ToArray();MissingPatterns=$missing.ToArray();JsonFormatOk=$formatOk;PowerShellParseErrors=$parseErrors}
}

function Invoke-AdaptiveHeuristicReviews {
    param([Parameter(Mandatory)]$Qualifications,[Parameter(Mandatory)]$Catalog,
        [Parameter(Mandatory)]$Store,[Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,[Parameter(Mandatory)][scriptblock]$ReviewMeasure,[string]$ReplayEvidenceSha256)
    $cases=@(Get-AdaptiveReviewCases)
    if ($cases.Count -ne 14) {throw 'REVIEW: legacy fixture count changed.'}
    $results=[Collections.Generic.List[object]]::new()
    $reviewService=$ReviewMeasure
    $summary=Join-Path $Store.Directory 'heuristic-summary.json'
    $save={
        $data=[ordered]@{Protocol='3.8';Campaign=$Store.IdentityHash;ScoreType='HEURISTIC_LEXICAL_EVIDENCE_NOT_FUNCTIONAL_CORRECTNESS'
            CasesPerVariant=$cases.Count;Models=$results.ToArray()}
        if ($ReplayEvidenceSha256) {$data.ReplayEvidenceSha256=$ReplayEvidenceSha256}
        Write-AdaptiveAtomicBytes $summary (Get-AdaptiveJsonBytes $data) -Replace
    }
    foreach ($qualification in @($Qualifications|Where-Object {$_.QualityEligible -eq $true})) {
        if (!(Get-AdaptiveFunctionalAdmission $qualification $Version)) {throw 'REVIEW: missing sequential quality admission.'}
        $candidate=@($Catalog.Candidates|Where-Object {$_.Name -ceq $qualification.Name -and $_.Digest -ceq $qualification.Digest})
        if ($candidate.Count -ne 1) {throw 'REVIEW: candidate identity mismatch.'}
        $row=[ordered]@{Name=$qualification.Name;Digest=$qualification.Digest;Context=$qualification.QualityContext;Cases=@();Attempted=0;Valid=0;EvidencePct=$null;Completed=$false}
        $results.Add($row)
        & $save
        foreach ($case in $cases) {
            if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60)) {return}
            $probe=[ordered]@{}
            foreach ($key in $qualification.QualitySettings.Keys) {$probe[$key]=$qualification.QualitySettings[$key]}
            $probe.Id="review-$($case.Id)"
            $probe.OutputTarget=$case.Output
            $probe.Kind='HeuristicReview'
            $probe.Repeats=1
            $probe.Retrieval=$false
            $probe.FixtureSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $case)
            if ($ReplayEvidenceSha256) {$probe.ReplayEvidenceSha256=$ReplayEvidenceSha256}
            $caseForReview=$case
            $cb={param($model,$settings) & $reviewService $model $settings $caseForReview}
            $measurement=Invoke-AdaptiveCheckpointedProbe $Store $candidate[0] $probe $cb
            $row.Cases+=@($measurement)
            $row.Attempted=@($row.Cases|Where-Object {$_.Status -in @('OK','INVALID_SAMPLE')}).Count
            $row.Valid=@($row.Cases|Where-Object {$_.Status -eq 'OK'}).Count
            $row.Completed=($row.Attempted -eq $cases.Count)
            if ($row.Completed) {
                $row.EvidencePct=[math]::Round((($row.Cases|Where-Object {$_.Status -eq 'OK'}|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Sum).Sum / $cases.Count),2)
            }
            & $save
        }
    }
}

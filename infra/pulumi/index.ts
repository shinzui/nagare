import * as pulumi from "@pulumi/pulumi";
import * as gcp from "@pulumi/gcp";
import { NagarePerimeter } from "./src/components/NagarePerimeter";
import { NagareNixCache } from "./src/components/NagareNixCache";
import { NagareAdminApiReader } from "./src/components/NagareAdminApiReader";
import { NagareLifecycleWorker } from "./src/components/NagareLifecycleWorker";
import { NagareDelegatedDeployer, delegatedRepositoryId, parseDelegatedDeployers } from "./src/components/NagareDelegatedDeployer";
import { NagareContentDomain, contentDomainSlug, parseContentDomains } from "./src/components/NagareContentDomain";
import { NagareWorkloadIdentity, parseWorkloadIdentity, workloadIdentityPoolId } from "./src/components/NagareWorkloadIdentity";
import { NagareAppBucket, appBucketComponentName, parseAppBuckets } from "./src/components/NagareAppBucket";
import { NagareCsiSnapshots, parseCsiSnapshots } from "./src/components/NagareCsiSnapshots";
import { NagareForgeVerifier, parseForgeVerifier } from "./src/components/NagareForgeVerifier";
import { buildSshCommand } from "./src/outputs";
import { parseCdnCertificateMode } from "./src/cdnCertificateMode";
import { resolveVmShape } from "./src/vmShape";
import { installResourceDeclarationGuard, shouldDeclareResource } from "./src/resourceDeclarations";

const cfg = new pulumi.Config();
const gcpCfg = new pulumi.Config("gcp");

const gcpProject = gcpCfg.require("project");
const region = gcpCfg.require("region");
const zone = gcpCfg.require("zone");
const resourceDeclarationGuard = installResourceDeclarationGuard();

// Project-specific config with defaults so a fresh checkout previews
// without extra setup. Local variable names are suffixed `Cfg` so they
// never collide with the exported stack-output names below (a Pulumi
// stack output is named after its exported binding, so the exports must
// literally be `baseDomain`, `instanceName`, etc.).
const instanceNameCfg = cfg.get("instanceName") ?? "nagare-01";
const vmShape = resolveVmShape(cfg);
const machineTypeCfg = vmShape.machineType;
const dataDiskSizeGbCfg = vmShape.dataDiskSizeGb;
const baseDomainCfg = cfg.get("baseDomain") ?? "apps.example.com";
const artifactRegistryIdCfg = cfg.get("artifactRegistryId") ?? "nagare";
const serviceAccountIdCfg = cfg.get("serviceAccountId") ?? "nagare-node";
const backupBucketNameCfg = cfg.get("backupBucket") ?? `${gcpProject}-nagare-backups`;
const imageBucketNameCfg = cfg.require("imageBucket"); // set in Pulumi.<context>.yaml
const enableNixCacheCfg = cfg.getBoolean("enableNixCache") ?? false;
const nixCacheBucketCfg = cfg.get("nixCacheBucket") ?? `${gcpProject}-nagare-nix-cache`;
// EP-196: the admin API's read-only inventory identity. Default false, so an
// existing stack previews unchanged until the admin API is enabled (EP-198).
const enableAdminApiReaderCfg = cfg.getBoolean("enableAdminApiReader") ?? false;
const adminApiReaderAccountIdCfg = cfg.get("adminApiReaderAccountId") ?? "nagare-admin-api";
const stateBucketCfg = cfg.get("stateBucket") ?? `${gcpProject}-nagare-pulumi-state`;
const adminApiInventoryPrefixCfg = cfg.get("adminApiInventoryPrefix") ?? `nagare/${pulumi.getStack()}/inventory`;
// EP-235 M2: the lifecycle event worker's identity. Default false, so an
// existing stack previews unchanged until the worker is enabled. It reads the
// inventory the admin API reader reads and writes the feed beside it.
const enableLifecycleWorkerCfg = cfg.getBoolean("enableLifecycleWorker") ?? false;
const lifecycleWorkerAccountIdCfg = cfg.get("lifecycleWorkerAccountId") ?? "nagare-events";
// EP-248 D6: one cloud principal per accepted, active delegation. nagarectl
// derives this list from the accepted head; absent, so an existing stack
// previews unchanged. The deployers write the same inventory the admin API
// reader reads, so they share its bucket and prefix keys.
const delegatedDeployersCfg = parseDelegatedDeployers(cfg.get("delegatedDeployers"));
// A second stack in an already provisioned project must not acquire another
// Pulumi ownership claim over the shared project API enablement resources.
const manageProjectApisCfg = cfg.getBoolean("manageProjectApis") ?? true;
// ADR 34: absent on a direct context, so its preview is unchanged.
const tunnelCfg = cfg.get("ingress") === "cloudflare-tunnel";
// EP-243 D2: set on a context moved from direct ingress, so its Cloud DNS zone is retained. EP-246 D2: a
// move to a new base domain sets it from its flip, while the context is still direct, so the zone keeps
// the old name. Empty is absent.
const retainedDnsNameCfg = cfg.get("retainedDnsName") || undefined;
// EP-285: the context's content domains, each with its own zone. nagarectl derives the list from
// NAGARE_CONTENT_DOMAINS and never on a tunnel context; absent, so an existing stack previews unchanged.
const contentDomainsCfg = parseContentDomains(cfg.get("contentDomains"));
if (tunnelCfg && contentDomainsCfg.length > 0) throw new Error("a tunnel context serves no content domain");
// EP-284: the accepted app buckets and the cluster issuer their workloads federate through. nagarectl
// derives both on every cloud context, tunnel or direct, and the identity only while a bucket exists;
// absent, so an existing stack previews unchanged.
const appBucketsCfg = parseAppBuckets(cfg.get("appBuckets"));
const workloadIdentityCfg = parseWorkloadIdentity(cfg.get("workloadIdentity"));
if (appBucketsCfg.length > 0 && workloadIdentityCfg === undefined) throw new Error("nagare:appBuckets needs nagare:workloadIdentity");
// EP-299: the persistent disk CSI controller's identity, federated through the same pool. nagarectl
// derives it once the cluster is accepted; absent, so an existing stack previews unchanged.
const csiSnapshotsCfg = parseCsiSnapshots(cfg.get("csiSnapshots"));
if (csiSnapshotsCfg !== undefined && workloadIdentityCfg === undefined) throw new Error("nagare:csiSnapshots needs nagare:workloadIdentity");
const forgeVerifierCfg = parseForgeVerifier(cfg.get("forgeVerifier"));
if (forgeVerifierCfg !== undefined && csiSnapshotsCfg === undefined) throw new Error("nagare:forgeVerifier needs nagare:csiSnapshots");
// EP-243: set only while a move has disabled the web rules; absent, the rules are unchanged.
const webRulesDisabledCfg = cfg.getBoolean("webRulesDisabled") ?? false;

// IP-10: EP-3 writes this after building+registering the NixOS image.
// `get` (not `require`) so the VM is simply omitted until it is set.
const imageSelfLink = cfg.get("nagareImageSelfLink");

// MasterPlan 11 / EP-56: opt-in for the standing Google Cloud CDN load
// balancer. Default false so existing `pulumi up` runs are byte-for-byte
// unchanged and the billable load balancer is never created implicitly.
const enableCdnCfg = cfg.getBoolean("enableCdn") ?? false;
// F43: an inventory context creates the CDN as reviewed cloud members first and
// keeps its apex on the VM (`cdnApex: false`); the default keeps older stacks unchanged.
const cdnApexCfg = cfg.getBoolean("cdnApex") ?? true;
const cdnCertificateModeCfg = parseCdnCertificateMode(cfg.get("cdnCertificateMode"));

// EP-99: GCP-level deletion protection for the VM. Default true — the API then
// refuses to delete the instance at all. The platform's *intended* rebuild path
// (docs/runbooks/disaster-recovery.md, "Replace the VM onto the fixed image")
// changes `nagareImageSelfLink`, which forces a Pulumi replacement, so the
// deliberate procedure is:
//   pulumi -C infra/pulumi config set vmDeletionProtection false && just infra-up
//   <perform the rebuild>
//   pulumi -C infra/pulumi config set vmDeletionProtection true  && just infra-up
// Two commands, not a code edit, and the default stays fail-closed.
const vmDeletionProtectionCfg = cfg.getBoolean("vmDeletionProtection") ?? true;

const bootDiskSizeGbCfg = vmShape.bootDiskSizeGb;
const bootDiskTypeCfg = vmShape.bootDiskType;

// EP-63: codify the GCP service APIs the topology needs. On a brand-new project
// these may be off; declaring them here makes `pulumi up` self-enable them, and
// the `dependsOn` below sequences enablement before any resource that uses them.
// `scripts/enable-apis.sh` enables the identical set out-of-band before the very
// first `pulumi up` (solving the EP-2 bootstrap chicken-and-egg); these resources
// make every subsequent `pulumi up` self-asserting. disableDependentServices /
// disableOnDestroy are false so `pulumi destroy` never turns an API off under
// another workload in a shared project (MasterPlan 12, EP-63 Decision Log).
const requiredApis = [
    "compute.googleapis.com",
    "dns.googleapis.com",
    "storage.googleapis.com",
    "artifactregistry.googleapis.com",
    "certificatemanager.googleapis.com",
    "iam.googleapis.com",
    "servicenetworking.googleapis.com",
    // EP-284: workload identity federation's token exchange and impersonation.
    "sts.googleapis.com",
    "iamcredentials.googleapis.com",
];
const apiServices = (manageProjectApisCfg ? requiredApis : []).map(
    (api) =>
        new gcp.projects.Service(`api-${api.split(".")[0]}`, {
            project: gcpProject,
            service: api,
            disableDependentServices: false,
            disableOnDestroy: false,
        }),
);

const perimeter = new NagarePerimeter(
    "nagare",
    {
        gcpProject,
        region,
        zone,
        instanceName: instanceNameCfg,
        machineType: machineTypeCfg,
        dataDiskSizeGb: dataDiskSizeGbCfg,
        tunnel: tunnelCfg,
        retainedDnsName: retainedDnsNameCfg,
        webRulesDisabled: webRulesDisabledCfg,
        baseDomain: baseDomainCfg,
        artifactRegistryId: artifactRegistryIdCfg,
        serviceAccountId: serviceAccountIdCfg,
        backupBucketName: backupBucketNameCfg,
        imageBucketName: imageBucketNameCfg,
        imageSelfLink,
        enableCdn: enableCdnCfg,
        cdnApex: cdnApexCfg,
        cdnCertificateMode: cdnCertificateModeCfg,
        vmDeletionProtection: vmDeletionProtectionCfg,
        bootDiskSizeGb: bootDiskSizeGbCfg,
        bootDiskType: bootDiskTypeCfg,
        externallyAttachedDisks: csiSnapshotsCfg !== undefined,
    },
    { dependsOn: apiServices },
);

const nixCache = shouldDeclareResource("nagare:env:NagareNixCache", "nagare-nix-cache") ? new NagareNixCache("nagare-nix-cache", {
    enabled: enableNixCacheCfg,
    gcpProject,
    region,
    bucketName: nixCacheBucketCfg,
    serviceAccountEmail: perimeter.serviceAccountEmail,
}, { dependsOn: apiServices }) : undefined;

// Constructed only when enabled: the reviewed cloud catalog of an existing
// context stays unchanged until EP-198 adds the reader's members to it.
const adminApiReader = enableAdminApiReaderCfg && shouldDeclareResource("nagare:env:NagareAdminApiReader", "nagare-admin-api-reader") ? new NagareAdminApiReader("nagare-admin-api-reader", {
    enabled: enableAdminApiReaderCfg,
    gcpProject,
    accountId: adminApiReaderAccountIdCfg,
    stateBucket: stateBucketCfg,
    inventoryPrefix: adminApiInventoryPrefixCfg,
}, { dependsOn: apiServices }) : undefined;

// Constructed only when enabled, as the reader is. No stack output, as the
// delegated deployers have none: nagarectl derives the email from the account
// ID, and a new output would change every existing stack's preview.
if (enableLifecycleWorkerCfg && shouldDeclareResource("nagare:env:NagareLifecycleWorker", "nagare-lifecycle-worker")) new NagareLifecycleWorker("nagare-lifecycle-worker", {
    enabled: enableLifecycleWorkerCfg,
    gcpProject,
    accountId: lifecycleWorkerAccountIdCfg,
    stateBucket: stateBucketCfg,
    inventoryPrefix: adminApiInventoryPrefixCfg,
    backupBucket: perimeter.backupBucket,
    adminApiReaderEmail: adminApiReader?.email,
}, { dependsOn: apiServices });

const delegatedRepositories = delegatedDeployersCfg.map((deployer) => delegatedRepositoryId(gcpProject, region, artifactRegistryIdCfg, deployer));
if (new Set(delegatedRepositories).size !== delegatedRepositories.length) {
    throw new Error("two delegated deployers name the same Artifact Registry repository");
}
// No stack output: nagarectl derives each account's email from its ID, and a
// new output would change every existing stack's preview.
for (const deployer of delegatedDeployersCfg) {
    const name = `nagare-delegated-deployer-${deployer.name}`;
    if (shouldDeclareResource("nagare:env:NagareDelegatedDeployer", name)) new NagareDelegatedDeployer(name, {
        gcpProject,
        region,
        platformRepositoryId: artifactRegistryIdCfg,
        inventoryBucket: stateBucketCfg,
        inventoryPrefix: adminApiInventoryPrefixCfg,
        deployer,
    }, { dependsOn: apiServices });
}

// No stack output, as the delegated deployers have none: `nagarectl domains check` describes the
// zone by its fixed name, and a new output would change every existing stack's preview.
for (const domain of contentDomainsCfg) {
    const name = `nagare-content-${contentDomainSlug(domain)}`;
    if (shouldDeclareResource("nagare:env:NagareContentDomain", name)) new NagareContentDomain(name, {
        gcpProject,
        domain,
        vmAddress: perimeter.publicIp,
        serviceAccountEmail: perimeter.serviceAccountEmail,
    }, { dependsOn: apiServices });
}

// No stack output, as the content domains have none: a new output would change every existing
// stack's preview. With no bucket and no CSI controller there is no pool either; both share one. The
// pool is named after the context, which is the stack.
if ((appBucketsCfg.length > 0 || csiSnapshotsCfg !== undefined) && workloadIdentityCfg !== undefined) {
    const projectNumber = gcp.organizations.getProjectOutput({ projectId: gcpProject }).number;
    const identity = shouldDeclareResource("nagare:env:NagareWorkloadIdentity", "nagare-workload-identity") ? new NagareWorkloadIdentity("nagare-workload-identity", {
        gcpProject,
        projectNumber,
        context: pulumi.getStack(),
        config: workloadIdentityCfg,
    }, { dependsOn: apiServices }) : undefined;
    for (const entry of appBucketsCfg) {
        const name = appBucketComponentName(entry.name);
        if (shouldDeclareResource("nagare:env:NagareAppBucket", name)) new NagareAppBucket(name, {
            gcpProject,
            region,
            projectNumber,
            poolId: workloadIdentityPoolId(pulumi.getStack()),
            entry,
        }, { dependsOn: identity === undefined ? apiServices : [...apiServices, identity] });
    }
    const csiSnapshots = csiSnapshotsCfg !== undefined && shouldDeclareResource("nagare:env:NagareCsiSnapshots", "nagare-csi-snapshots") ? new NagareCsiSnapshots("nagare-csi-snapshots", {
        gcpProject,
        projectNumber,
        zone,
        instanceName: instanceNameCfg,
        poolId: workloadIdentityPoolId(pulumi.getStack()),
        nodeServiceAccountEmail: perimeter.serviceAccountEmail,
        config: csiSnapshotsCfg,
    }, { dependsOn: identity === undefined ? apiServices : [...apiServices, identity] }) : undefined;
    if (forgeVerifierCfg !== undefined && shouldDeclareResource("nagare:env:NagareForgeVerifier", "nagare-forge-verifier")) new NagareForgeVerifier("nagare-forge-verifier", {
        gcpProject,
        projectNumber,
        poolId: workloadIdentityPoolId(pulumi.getStack()),
        config: forgeVerifierCfg,
    }, { dependsOn: [...apiServices, ...(identity === undefined ? [] : [identity]), ...(csiSnapshots === undefined ? [] : [csiSnapshots])] });
}

// Integration Point 1 — the stable core stack-output names. The exported
// binding name *is* the stack-output name, so do not rename any of these
// without updating the MasterPlan and the consuming plans (EP-3/4/6/7).
export const publicIp = perimeter.publicIp;
export const apexIp = perimeter.apexIp;
export const baseDomain = baseDomainCfg;
export const instanceName = perimeter.instanceName;
export const serviceAccountEmail = perimeter.serviceAccountEmail;
export const dataDiskName = perimeter.dataDiskName;
export const dnsZoneName = perimeter.dnsZoneName;
export const artifactRegistry = perimeter.artifactRegistry;
export const backupBucket = perimeter.backupBucket;
export const nixCacheEnabled = nixCache?.enabled ?? pulumi.output(false);
export const nixCacheBucket = nixCache?.bucket ?? pulumi.output("");
export const nixCacheHmacAccessId = nixCache?.hmacAccessId ?? pulumi.output("");
export const nixCacheHmacSecret = nixCache?.hmacSecret ?? pulumi.secret("");
export const adminApiReaderEnabled = adminApiReader?.enabled ?? pulumi.output(false);
export const adminApiReaderEmail = adminApiReader?.email ?? pulumi.output("");
export const adminApiProjectNumber = adminApiReader?.projectNumber ?? pulumi.output("");
export const sshCommand = buildSshCommand(perimeter.instanceName, zone, gcpProject);

// MasterPlan 11 / EP-56 — Integration Point 2. The exported binding name *is*
// the stack-output name, so these are the exact `cdnGlobalIp` /
// `cdnBackendService` / `cdnUrlMap` contract EP-58 reads via
// `pulumi stack output`. Do not rename without updating the MasterPlan and EP-58.
export const cdnGlobalIp = perimeter.cdnGlobalIp;
export const cdnBackendService = perimeter.cdnBackendService;
export const cdnUrlMap = perimeter.cdnUrlMap;
export const cdnCertificate = perimeter.cdnCertificate;
export const cdnCertificateMap = perimeter.cdnCertificateMap;
export const cdnCertificateMode = perimeter.cdnCertificateMode;

// When the inventory adapter supplied a validated bundle, every provider and
// component registration above must have consumed exactly one declaration.
resourceDeclarationGuard.assertComplete();

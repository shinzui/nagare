import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

type Registration = { pulumiType: string; pulumiName: string };
type CatalogEntry = { key?: string; type: string; name: string; parent: string | null; layer: number };

async function observeProgram(variant: string): Promise<void> {
    const observed: Registration[] = [];
    const config: Record<string, string> = {
        "gcp:project": "example-project",
        "gcp:region": "us-west1",
        "gcp:zone": "us-west1-a",
        "nagare:imageBucket": "example-images",
    };
    if (variant.includes("foundation-managed")) config["nagare:manageProjectApis"] = "false";
    if (variant.includes("image") || variant.includes("cdn-")) config["nagare:nagareImageSelfLink"] = "projects/example-project/global/images/nagare-image";
    if (variant.includes("cache")) config["nagare:enableNixCache"] = "true";
    if (variant.includes("tunnel")) config["nagare:ingress"] = "cloudflare-tunnel";
    if (variant.includes("retained")) config["nagare:retainedDnsName"] = "apps.example.com";
    if (variant.includes("retained") && !variant.includes("tunnel")) config["nagare:baseDomain"] = "new.example.org";
    if (variant.includes("admin-api")) config["nagare:enableAdminApiReader"] = "true";
    if (variant.includes("lifecycle-worker")) config["nagare:enableLifecycleWorker"] = "true";
    if (variant.includes("content-domain")) config["nagare:contentDomains"] = "example.org";
    if (variant.includes("csi-snapshots")) {
        config["nagare:csiSnapshots"] = JSON.stringify({ projectNumber: "123456789", subject: "system:serviceaccount:nagare-csi:pd-controller", accountId: "nagare-csi-0123456789abcdef", roleSuffix: "0123456789abcdef", resourcePrefix: "nagare-csi-0123456789" });
    }
    if (variant.includes("forge-verifier")) {
        config["nagare:forgeVerifier"] = JSON.stringify({ projectNumber: "123456789", subject: "system:serviceaccount:nagare-csi:forge-verifier", accountId: "nagare-forge-0123456789abcdef", roleSuffix: "0123456789abcdef" });
    }
    if (variant.includes("app-bucket") || variant.includes("csi-snapshots")) {
        config["nagare:workloadIdentity"] = JSON.stringify({ issuer: "https://kubernetes.default.svc.cluster.local", jwks: { keys: [{ kty: "RSA", alg: "RS256", use: "sig", kid: "k1", n: "AQAB", e: "AQAB" }] } });
    }
    if (variant.includes("app-bucket")) {
        config["nagare:appBuckets"] = JSON.stringify([{
            name: "publications",
            bucket: "example-project-dev-publications",
            retired: false,
            expire: [{ prefix: "staging/", afterDays: 1 }],
            grants: [
                { subject: "system:serviceaccount:personal:nagare-wl-api", accountId: "nagare-wl-signer", access: "read-write", signUrls: true },
                { subject: "system:serviceaccount:personal:nagare-wl-gateway", accountId: "nagare-wl-reader", access: "read-only", signUrls: false },
            ],
        }]);
    }
    if (variant.includes("delegated-deployer")) {
        config["nagare:delegatedDeployers"] = JSON.stringify([
            { name: "example", accountId: "nagare-deployer-example", imageRepository: "us-west1-docker.pkg.dev/example-project/example-images" },
        ]);
    }
    if (variant.includes("cdn-legacy")) {
        config["nagare:enableCdn"] = "true";
        config["nagare:cdnCertificateMode"] = "legacy";
    }
    if (variant.includes("cdn-manager")) {
        config["nagare:enableCdn"] = "true";
        config["nagare:cdnCertificateMode"] = "certificate-map";
    }
    if (variant.includes("cdn-prepare")) {
        config["nagare:enableCdn"] = "true";
        config["nagare:cdnCertificateMode"] = "prepare";
    }
    process.env.PULUMI_CONFIG = JSON.stringify(config);
    if (process.env.NAGARE_TEST_DECLARATIONS) {
        process.env.NAGARE_RESOURCE_DECLARATIONS = process.env.NAGARE_TEST_DECLARATIONS;
    } else {
        delete process.env.NAGARE_RESOURCE_DECLARATIONS;
    }
    const pulumi = await import("@pulumi/pulumi");
    await pulumi.runtime.setMocks({
        call: (args) => args.token === "gcp:organizations/getProject:getProject" ? { ...args.inputs, number: "123456789" } : args.inputs,
        newResource: (args) => {
            if (args.type.startsWith("gcp:") || args.type.startsWith("nagare:")) {
                observed.push({ pulumiType: args.type, pulumiName: args.name });
            }
            return {
                id: `${args.name}-id`,
                state: {
                    ...args.inputs,
                    id: `${args.name}-id`,
                    name: args.inputs.name ?? args.name,
                    selfLink: `https://example.invalid/${args.name}`,
                    email: `${args.name}@example-project.iam.gserviceaccount.com`,
                    accessId: `${args.name}-access-id`,
                    secret: `${args.name}-secret`,
                    managed: args.inputs.managed ? { ...args.inputs.managed, state: "ACTIVE" } : undefined,
                    managedZone: args.inputs.managedZone ?? "nagare-zone",
                    dnsResourceRecords: [{ name: "_acme.example.invalid.", type: "CNAME", data: "authorization.example.invalid." }],
                },
            };
        },
    }, "nagare", "dev", true);
    let outputs: string[] = [];
    await pulumi.runtime.runInPulumiStack(async () => {
        outputs = Object.keys(await import("../index")).sort();
        return {};
    });
    await pulumi.runtime.disconnect();
    observed.sort((left, right) => `${left.pulumiType}\0${left.pulumiName}`.localeCompare(`${right.pulumiType}\0${right.pulumiName}`));
    process.stdout.write(`${JSON.stringify(process.env.NAGARE_TEST_OUTPUTS ? outputs : observed)}\n`);
}

function runVariant(variant: string, declarations?: string): Registration[] {
    const env = { ...process.env };
    if (declarations) env.NAGARE_TEST_DECLARATIONS = declarations;
    const result = spawnSync(process.execPath, [__filename, variant], { encoding: "utf8", env });
    if (result.status !== 0) throw new Error(`resource program fixture ${variant} failed: ${result.stderr}${result.stdout}`);
    return JSON.parse(result.stdout.trim()) as Registration[];
}

// The program's stack output names: the module's exports.
function runOutputs(variant: string): string[] {
    const result = spawnSync(process.execPath, [__filename, variant], { encoding: "utf8", env: { ...process.env, NAGARE_TEST_OUTPUTS: "1" } });
    if (result.status !== 0) throw new Error(`resource program fixture ${variant} failed: ${result.stderr}${result.stdout}`);
    return JSON.parse(result.stdout.trim()) as string[];
}

function canonicalJson(value: unknown): string {
    if (value === null || typeof value === "boolean" || typeof value === "number" || typeof value === "string") return JSON.stringify(value);
    if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
    const object = value as Record<string, unknown>;
    return `{${Object.keys(object).sort().map((key) => `${JSON.stringify(key)}:${canonicalJson(object[key])}`).join(",")}}`;
}

function verifyGuardedVariant(variant: string, observed: Registration[]): void {
    const temporary = mkdtempSync(join(tmpdir(), "nagare-resource-parity-"));
    try {
        const registrations = observed.map((registration, index) => ({
            resourceId: `platform:cloud/native-${index}/resource`,
            ...registration,
            pulumiUrn: `urn:pulumi:dev::nagare::${registration.pulumiType}::${registration.pulumiName}`,
            specDigest: "1".repeat(64),
            class: "managed",
        }));
        const declarationPath = join(temporary, "declarations.json");
        writeFileSync(declarationPath, canonicalJson({
            version: 1,
            context: "dev",
            project: "example-project",
            stack: "dev",
            scope: [{ kind: "Platform", name: "cloud" }],
            resources: [],
            registrations,
            bundleDigest: createHash("sha256").update(canonicalJson(registrations), "utf8").digest("hex"),
        }));
        const guarded = runVariant(variant, declarationPath);
        assert(JSON.stringify(guarded) === JSON.stringify(observed), `${variant} declaration guard changed complete membership`);
    } finally {
        rmSync(temporary, { recursive: true, force: true });
    }
}

function verifyCollectedVariant(variant: string, observed: Registration[], omittedNames: string[]): void {
    const temporary = mkdtempSync(join(tmpdir(), "nagare-collection-parity-"));
    try {
        const registrations = observed.map((registration, index) => ({
            resourceId: `platform:cloud/native-${index}/resource`, ...registration,
            pulumiUrn: `urn:pulumi:dev::nagare::${registration.pulumiType}::${registration.pulumiName}`,
            specDigest: "1".repeat(64), class: "managed",
        }));
        const collections = registrations.filter((r) => omittedNames.includes(r.pulumiName));
        const declarationPath = join(temporary, "declarations.json");
        writeFileSync(declarationPath, canonicalJson({
            version: 2, context: "dev", project: "example-project", stack: "dev",
            scope: [{kind: "Platform", name: "cloud"}], resources: [], registrations, collections,
            bundleDigest: createHash("sha256").update(canonicalJson(registrations), "utf8").digest("hex"),
        }));
        const actual = runVariant(variant, declarationPath);
        const expected = observed.filter((r) => !omittedNames.includes(r.pulumiName));
        assert(JSON.stringify(actual) === JSON.stringify(expected), "collection changed an unselected registration");
    } finally {
        rmSync(temporary, {recursive: true, force: true});
    }
}

function names(values: Registration[]): Set<string> {
    return new Set(values.map((value) => `${value.pulumiType}::${value.pulumiName}`));
}

function assert(condition: boolean, message: string): void {
    if (!condition) throw new Error(message);
}

async function main(): Promise<void> {
    const variant = process.argv[2];
    if (variant) {
        await observeProgram(variant);
        return;
    }
    const base = runVariant("base");
    const foundationManaged = runVariant("foundation-managed");
    const foundationManagedCache = runVariant("foundation-managed-cache");
    const foundationManagedImage = runVariant("foundation-managed-image");
    const foundationManagedAdminApi = runVariant("foundation-managed-admin-api");
    const foundationManagedDeployer = runVariant("foundation-managed-delegated-deployer");
    const foundationManagedLifecycleWorker = runVariant("foundation-managed-lifecycle-worker");
    const foundationManagedAdminApiLifecycleWorker = runVariant("foundation-managed-admin-api-lifecycle-worker");
    const foundationManagedContentDomain = runVariant("foundation-managed-content-domain");
    const foundationManagedAppBucket = runVariant("foundation-managed-app-bucket");
    const foundationManagedCsi = runVariant("foundation-managed-csi-snapshots");
    const foundationManagedBucketCsi = runVariant("foundation-managed-app-bucket-csi-snapshots");
    // ADR 34: a tunnel context keeps only the IAP SSH rule and declares no Cloud DNS.
    const tunnel = runVariant("foundation-managed-image-tunnel");
    const tunnelNames = names(tunnel);
    const tunnelOmitted = ["nagare-network-fw-web", "nagare-network-fw-lb-health", "nagare-network-fw-tailscale", "nagare-zone", "nagare-iam-dns-zone", "nagare-iam-dns-read", "nagare-wildcard", "nagare-apex"];
    for (const name of tunnelOmitted) {
        assert(![...tunnelNames].some((key) => String(key).endsWith(`::${name}`) || String(key) === name), `tunnel variant still declares ${name}`);
    }
    assert([...tunnelNames].some((key) => String(key).includes("nagare-network-fw-iap-ssh")), "tunnel variant lost the IAP SSH rule");
    verifyGuardedVariant("foundation-managed-image-tunnel", tunnel);
    // EP-243 D2: a context moved onto the tunnel keeps exactly its Cloud DNS set and still opens no web port.
    const retained = runVariant("foundation-managed-image-tunnel-retained");
    const retainedNames = names(retained);
    const dnsSet = ["nagare-zone", "nagare-iam-dns-zone", "nagare-iam-dns-read", "nagare-wildcard", "nagare-apex"];
    const declares = (set: Set<unknown>, name: string) => [...set].some((key) => String(key).endsWith(`::${name}`) || String(key) === name);
    for (const name of dnsSet) assert(declares(retainedNames, name), `the retained variant lost ${name}`);
    for (const name of ["nagare-network-fw-web", "nagare-network-fw-lb-health", "nagare-network-fw-tailscale"]) {
        assert(!declares(retainedNames, name), `the retained variant still opens ${name}`);
    }
    assert(declares(retainedNames, "nagare-network-fw-iap-ssh"), "the retained variant lost the IAP SSH rule");
    const directDns = [...names(runVariant("foundation-managed-image"))].filter((key) => dnsSet.some((name) => String(key).endsWith(`::${name}`))).sort();
    const retainedDns = [...retainedNames].filter((key) => dnsSet.some((name) => String(key).endsWith(`::${name}`))).sort();
    assert(JSON.stringify(directDns) === JSON.stringify(retainedDns), "the retained Cloud DNS set differs from the direct context's");
    verifyGuardedVariant("foundation-managed-image-tunnel-retained", retained);
    // EP-246 D2: a direct context whose move to a new base has flipped keeps every registration it had.
    const flipped = runVariant("foundation-managed-image-retained");
    assert(JSON.stringify(flipped) === JSON.stringify(runVariant("foundation-managed-image")), "a flipped base move changed the cloud registrations");
    verifyGuardedVariant("foundation-managed-image-retained", flipped);
    const image = runVariant("image");
    const cache = runVariant("cache");
    const legacyCdn = runVariant("cdn-legacy");
    const prepareCdn = runVariant("cdn-prepare");
    const managerCdn = runVariant("cdn-manager");
    for (const [label, registrations] of Object.entries({ base, foundationManaged, foundationManagedCache, foundationManagedImage, image, cache, legacyCdn, prepareCdn, managerCdn })) {
        assert(names(registrations).size === registrations.length, `${label} contains duplicate native registrations`);
    }
    verifyCollectedVariant("foundation-managed", foundationManaged, ["nagare-network-fw-web"]);
    verifyCollectedVariant("foundation-managed", foundationManaged,
        ["nagare-network-fw-web", "nagare-network-fw-iap-ssh", "nagare-network-fw-lb-health", "nagare-network-fw-tailscale", "nagare-network-subnet"]);
    verifyCollectedVariant("foundation-managed-image", foundationManagedImage, ["nagare-01"]);
    verifyCollectedVariant("foundation-managed", foundationManaged, ["nagare-nix-cache"]);
    for (const [variant, observed, selected] of [
        ["foundation-managed-cache", foundationManagedCache, ["nagare-nix-cache"]],
        ["foundation-managed", foundationManaged, ["nagare-network"]],
    ] as [string, Registration[], string[]][]) {
        let refused = false;
        try { verifyCollectedVariant(variant, observed, selected); } catch { refused = true; }
        assert(refused, "component omission silently removed unselected child resources");
    }
    verifyGuardedVariant("base", base);
    verifyGuardedVariant("foundation-managed", foundationManaged);
    verifyGuardedVariant("foundation-managed-cache", foundationManagedCache);
    verifyGuardedVariant("foundation-managed-image", foundationManagedImage);
    verifyGuardedVariant("foundation-managed-admin-api", foundationManagedAdminApi);
    verifyGuardedVariant("foundation-managed-delegated-deployer", foundationManagedDeployer);
    verifyGuardedVariant("foundation-managed-lifecycle-worker", foundationManagedLifecycleWorker);
    verifyGuardedVariant("foundation-managed-admin-api-lifecycle-worker", foundationManagedAdminApiLifecycleWorker);
    verifyGuardedVariant("foundation-managed-content-domain", foundationManagedContentDomain);
    verifyGuardedVariant("foundation-managed-app-bucket", foundationManagedAppBucket);
    verifyGuardedVariant("foundation-managed-csi-snapshots", foundationManagedCsi);
    verifyGuardedVariant("foundation-managed-app-bucket-csi-snapshots", foundationManagedBucketCsi);
    verifyGuardedVariant("image", image);
    verifyGuardedVariant("cache", cache);
    verifyGuardedVariant("cdn-legacy", legacyCdn);
    verifyGuardedVariant("cdn-prepare", prepareCdn);
    verifyGuardedVariant("cdn-manager", managerCdn);
    assert(base.length === 33, `base cloud topology changed: expected 33 registrations, got ${base.length}`);
    assert(foundationManaged.length === base.length - 9,
        "foundation-managed topology must omit the nine API registrations owned by the reviewed foundation");
    const catalog = JSON.parse(readFileSync(join(__dirname, "../../resource-catalog.json"), "utf8")) as {
        version: number;
        foundationManaged: CatalogEntry[];
        nixCacheEnabled: CatalogEntry[];
        imageEnabled: CatalogEntry[];
        cdnEnabled: CatalogEntry[];
        adminApiReaderEnabled: CatalogEntry[];
        delegatedDeployerEnabled: CatalogEntry[];
        lifecycleWorkerEnabled: CatalogEntry[];
        lifecycleWorkerAdminApiEnabled: CatalogEntry[];
        contentDomainEnabled: CatalogEntry[];
        workloadIdentityEnabled: CatalogEntry[];
        appBucketEnabled: CatalogEntry[];
        appBucketGrantEnabled: CatalogEntry[];
        appBucketSignerEnabled: CatalogEntry[];
        csiSnapshotsEnabled: CatalogEntry[];
        forgeVerifierEnabled: CatalogEntry[];
    };
    assert(catalog.version === 1, "cloud resource catalog version changed");
    const catalogNames = catalog.foundationManaged.map(({ type, name }) => `${type}::${name}`).sort();
    const nativeNames = foundationManaged.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(catalogNames) === JSON.stringify(nativeNames),
        "reviewed cloud catalog differs from registrations in the actual Pulumi program");
    const withCache = catalog.foundationManaged.concat(catalog.nixCacheEnabled);
    const cacheNames = withCache.map(({ type, name }) => `${type}::${name}`).sort();
    const nativeCacheNames = foundationManagedCache.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(cacheNames) === JSON.stringify(nativeCacheNames),
        "reviewed cloud cache catalog differs from registrations in the actual Pulumi program");
    const withImage = catalog.foundationManaged.concat(catalog.imageEnabled);
    const imageNames = withImage.map(({ type, name }) => `${type}::${name}`).sort();
    const nativeImageNames = foundationManagedImage.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(imageNames) === JSON.stringify(nativeImageNames),
        "reviewed cloud image catalog differs from registrations in the actual Pulumi program");
    // EP-198: the admin API reader is exactly what enableAdminApiReader adds.
    const withAdminApi = catalog.foundationManaged.concat(catalog.adminApiReaderEnabled);
    const adminApiNames = withAdminApi.map(({ type, name }) => `${type}::${name}`).sort();
    const nativeAdminApiNames = foundationManagedAdminApi.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(adminApiNames) === JSON.stringify(nativeAdminApiNames),
        "reviewed cloud admin API reader catalog differs from registrations in the actual Pulumi program");
    // EP-198: an existing context enables the reader later. Its creates become one grouped
    // operation, and an existing member ordered after any of them would wait for the group
    // while the group waits for it. Every reader layer is therefore above every other one.
    const otherLayers = catalog.foundationManaged.concat(catalog.nixCacheEnabled, catalog.imageEnabled, catalog.cdnEnabled).map((entry) => entry.layer);
    const readerFloor = Math.min(...catalog.adminApiReaderEnabled.map((entry) => entry.layer));
    assert(readerFloor > Math.max(...otherLayers),
        "an admin API reader layer is not above every other catalog layer, so an existing member can be ordered after the reader's grouped create");
    // F43: the CDN section is exactly what the legacy-certificate CDN adds to the image topology.
    const cdnNames = catalog.cdnEnabled.map(({ type, name }) => `${type}::${name}`).sort();
    const imageSet = names(image);
    const nativeCdnNames = [...names(legacyCdn)].filter((name) => !imageSet.has(name)).sort();
    assert(JSON.stringify(cdnNames) === JSON.stringify(nativeCdnNames),
        "reviewed cloud CDN catalog differs from registrations in the actual Pulumi program");
    // EP-248 D6: the delegated deployer section is a template, instantiated once per
    // delegation by nagarectl with the deployer's name for {deployer}: exactly what one
    // nagare:delegatedDeployers entry adds. Its layers sit above every other section's
    // for the same reason as the reader's.
    const deployerEntries = catalog.delegatedDeployerEnabled.map((entry) => ({
        ...entry,
        key: (entry.key ?? entry.name).replace(/\{deployer\}/g, "example"),
        name: entry.name.replace(/\{deployer\}/g, "example"),
        parent: entry.parent === null ? null : entry.parent.replace(/\{deployer\}/g, "example"),
    }));
    assert(catalog.delegatedDeployerEnabled.every((entry) => entry.name.includes("{deployer}")), "a delegated deployer catalog entry is not per deployer");
    const deployerNames = catalog.foundationManaged.concat(deployerEntries).map(({ type, name }) => `${type}::${name}`).sort();
    const nativeDeployerNames = foundationManagedDeployer.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(deployerNames) === JSON.stringify(nativeDeployerNames),
        "reviewed cloud delegated deployer catalog differs from registrations in the actual Pulumi program");
    const deployerFloor = Math.min(...deployerEntries.map((entry) => entry.layer));
    assert(deployerFloor > Math.max(...otherLayers, ...catalog.adminApiReaderEnabled.map((entry) => entry.layer)),
        "a delegated deployer layer is not above every other catalog layer");
    // EP-235 M2: the lifecycle worker is exactly what enableLifecycleWorker adds, and an
    // existing context enables it later, so its layers sit above every other section's.
    const lifecycleWorkerNames = catalog.foundationManaged.concat(catalog.lifecycleWorkerEnabled).map(({ type, name }) => `${type}::${name}`).sort();
    const nativeLifecycleWorkerNames = foundationManagedLifecycleWorker.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(lifecycleWorkerNames) === JSON.stringify(nativeLifecycleWorkerNames),
        "reviewed cloud lifecycle worker catalog differs from registrations in the actual Pulumi program");
    const lifecycleWorkerFloor = Math.min(...catalog.lifecycleWorkerEnabled.map((entry) => entry.layer));
    assert(lifecycleWorkerFloor > Math.max(...otherLayers, ...catalog.adminApiReaderEnabled.map((entry) => entry.layer), ...deployerEntries.map((entry) => entry.layer)),
        "a lifecycle worker layer is not above every other catalog layer");
    // EP-279: with the admin API reader too, the worker adds exactly the reader's feed read.
    const lifecycleApiNames = catalog.foundationManaged.concat(catalog.adminApiReaderEnabled, catalog.lifecycleWorkerEnabled, catalog.lifecycleWorkerAdminApiEnabled).map(({ type, name }) => `${type}::${name}`).sort();
    const nativeLifecycleApiNames = foundationManagedAdminApiLifecycleWorker.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(lifecycleApiNames) === JSON.stringify(nativeLifecycleApiNames),
        "reviewed cloud lifecycle worker catalog with the admin API differs from registrations in the actual Pulumi program");
    assert(Math.min(...catalog.lifecycleWorkerAdminApiEnabled.map((entry) => entry.layer)) >= lifecycleWorkerFloor,
        "the admin API's feed read is below the lifecycle worker's layers");
    // Disabled, the worker leaves the program as it was: no registration and,
    // enabled or not, no stack output, so an existing stack's preview is unchanged.
    for (const [label, registrations] of Object.entries({ base, foundationManaged, foundationManagedAdminApi, foundationManagedDeployer })) {
        assert(!registrations.some(({ pulumiName }) => pulumiName.startsWith("nagare-lifecycle-worker")), `${label} declares the disabled lifecycle worker`);
    }
    const baseOutputs = runOutputs("foundation-managed");
    assert(JSON.stringify(runOutputs("foundation-managed-lifecycle-worker")) === JSON.stringify(baseOutputs), "the lifecycle worker changes the stack outputs");
    assert(JSON.stringify(runOutputs("foundation-managed-admin-api-lifecycle-worker")) === JSON.stringify(runOutputs("foundation-managed-admin-api")), "the lifecycle worker changes the admin API stack's outputs");
    assert(!baseOutputs.some((output) => output.toLowerCase().includes("lifecycle")), "the program exports a lifecycle worker output");
    // EP-285: the content domain section is a template, instantiated once per listed domain by
    // nagarectl with the domain's slug for {domain}: exactly what one nagare:contentDomains entry adds.
    // An existing context lists a domain later, so its layers sit above every other section's.
    const contentEntries = catalog.contentDomainEnabled.map((entry) => ({
        ...entry,
        key: (entry.key ?? entry.name).replace(/\{domain\}/g, "example-org"),
        name: entry.name.replace(/\{domain\}/g, "example-org"),
        parent: entry.parent === null ? null : entry.parent.replace(/\{domain\}/g, "example-org"),
    }));
    assert(catalog.contentDomainEnabled.every((entry) => entry.name.includes("{domain}")), "a content domain catalog entry is not per domain");
    const contentNames = catalog.foundationManaged.concat(contentEntries).map(({ type, name }) => `${type}::${name}`).sort();
    const nativeContentNames = foundationManagedContentDomain.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(contentNames) === JSON.stringify(nativeContentNames),
        "reviewed cloud content domain catalog differs from registrations in the actual Pulumi program");
    const contentFloor = Math.min(...contentEntries.map((entry) => entry.layer));
    assert(contentFloor > Math.max(...otherLayers, ...catalog.adminApiReaderEnabled.map((entry) => entry.layer), ...deployerEntries.map((entry) => entry.layer), ...catalog.lifecycleWorkerEnabled.map((entry) => entry.layer), ...catalog.lifecycleWorkerAdminApiEnabled.map((entry) => entry.layer)),
        "a content domain layer is not above every other catalog layer");
    assert(JSON.stringify(runOutputs("foundation-managed-content-domain")) === JSON.stringify(baseOutputs), "a content domain changes the stack outputs");
    let tunnelRefused = false;
    try { runVariant("foundation-managed-image-tunnel-content-domain"); } catch { tunnelRefused = true; }
    assert(tunnelRefused, "a tunnel context declared a content domain");
    // EP-284: the pool is one section, present only with a bucket. The bucket section is a template
    // instantiated per nagare:appBuckets entry with its name for {bucket}; the grant section per grant
    // of that bucket with its accountId for {grant}; the signer section only for a grant that signs.
    // An existing context adds a bucket later, so these layers sit above every other section's, and
    // the pool's below the buckets', whose federation grants name it.
    const instantiate = (entries: CatalogEntry[], values: Record<string, string>) => entries.map((entry) => {
        const fill = (raw: string) => Object.entries(values).reduce((text, [placeholder, value]) => text.split(`{${placeholder}}`).join(value), raw);
        return { ...entry, key: fill(entry.key ?? entry.name), name: fill(entry.name), parent: entry.parent === null ? null : fill(entry.parent) };
    });
    assert(catalog.appBucketEnabled.every((entry) => entry.name.includes("{bucket}")), "an app bucket catalog entry is not per bucket");
    assert(catalog.appBucketGrantEnabled.concat(catalog.appBucketSignerEnabled).every((entry) => entry.name.includes("{bucket}") && entry.name.includes("{grant}")),
        "an app bucket grant catalog entry is not per bucket and grant");
    const bucketEntries = catalog.workloadIdentityEnabled.concat(
        instantiate(catalog.appBucketEnabled, { bucket: "publications" }),
        instantiate(catalog.appBucketGrantEnabled, { bucket: "publications", grant: "nagare-wl-signer" }),
        instantiate(catalog.appBucketSignerEnabled, { bucket: "publications", grant: "nagare-wl-signer" }),
        instantiate(catalog.appBucketGrantEnabled, { bucket: "publications", grant: "nagare-wl-reader" }),
    );
    const bucketNames = catalog.foundationManaged.concat(bucketEntries).map(({ type, name }) => `${type}::${name}`).sort();
    const nativeBucketNames = foundationManagedAppBucket.map(({ pulumiType, pulumiName }) => `${pulumiType}::${pulumiName}`).sort();
    assert(JSON.stringify(bucketNames) === JSON.stringify(nativeBucketNames),
        "reviewed cloud app bucket catalog differs from registrations in the actual Pulumi program");
    const bucketFloor = Math.min(...bucketEntries.map((entry) => entry.layer));
    assert(bucketFloor > Math.max(...otherLayers, ...catalog.adminApiReaderEnabled.map((entry) => entry.layer), ...deployerEntries.map((entry) => entry.layer), ...catalog.lifecycleWorkerEnabled.map((entry) => entry.layer), ...catalog.lifecycleWorkerAdminApiEnabled.map((entry) => entry.layer), ...contentEntries.map((entry) => entry.layer)),
        "an app bucket layer is not above every other catalog layer");
    assert(Math.max(...catalog.workloadIdentityEnabled.map((entry) => entry.layer)) < Math.min(...bucketEntries.filter((entry) => entry.name.startsWith("nagare-bucket-")).map((entry) => entry.layer)),
        "a workload identity layer is not below every app bucket layer");
    assert(JSON.stringify(runOutputs("foundation-managed-app-bucket")) === JSON.stringify(baseOutputs), "an app bucket changes the stack outputs");
    for (const [label, registrations] of Object.entries({ base, foundationManaged, foundationManagedContentDomain, tunnel })) {
        assert(!registrations.some(({ pulumiName }) => pulumiName.startsWith("nagare-bucket-") || pulumiName.startsWith("nagare-workload-identity")), `${label} declares an app bucket or pool`);
    }
    // Buckets apply to a tunnel context too.
    const tunnelBucket = runVariant("foundation-managed-image-tunnel-app-bucket");
    assert(JSON.stringify([...names(tunnelBucket)].filter((key) => !names(tunnel).has(key)).sort()) === JSON.stringify(nativeBucketNames.filter((key) => !catalogNames.includes(key))),
        "a tunnel context does not declare the same app bucket resources");
    // EP-299: the CSI controller's section with the pool is exactly what nagare:csiSnapshots adds, and
    // with a bucket too the pool is still declared once. Its layers sit above every other section's.
    const label = ({ type, name }: CatalogEntry) => `${type}::${name}`;
    const csiNames = catalog.foundationManaged.concat(catalog.workloadIdentityEnabled, catalog.csiSnapshotsEnabled).map(label).sort();
    assert(JSON.stringify(csiNames) === JSON.stringify([...names(foundationManagedCsi)].sort()),
        "reviewed cloud CSI catalog differs from registrations in the actual Pulumi program");
    const bucketCsiNames = catalog.foundationManaged.concat(bucketEntries, catalog.csiSnapshotsEnabled).map(label).sort();
    assert(foundationManagedBucketCsi.length === names(foundationManagedBucketCsi).size, "a bucket and the CSI controller register a resource twice");
    assert(JSON.stringify(bucketCsiNames) === JSON.stringify([...names(foundationManagedBucketCsi)].sort()),
        "reviewed cloud catalog with a bucket and the CSI controller differs from the actual Pulumi program");
    assert(Math.min(...catalog.csiSnapshotsEnabled.map((entry) => entry.layer)) > Math.max(...otherLayers, ...bucketEntries.map((entry) => entry.layer)),
        "a CSI controller layer is not above every other catalog layer");
    assert(JSON.stringify(runOutputs("foundation-managed-csi-snapshots")) === JSON.stringify(baseOutputs), "the CSI controller changes the stack outputs");
    // EP-300: the Forge verifier's section is exactly what nagare:forgeVerifier adds to the controller's.
    const forge = runVariant("foundation-managed-csi-snapshots-forge-verifier");
    assert(forge.length === names(forge).size, "the Forge verifier registers a resource twice");
    assert(JSON.stringify([...names(forge)].sort()) === JSON.stringify(csiNames.concat(catalog.forgeVerifierEnabled.map(label)).sort()),
        "reviewed cloud Forge verifier catalog differs from registrations in the actual Pulumi program");
    assert(Math.min(...catalog.forgeVerifierEnabled.map((entry) => entry.layer)) > Math.max(...catalog.csiSnapshotsEnabled.map((entry) => entry.layer)),
        "a Forge verifier layer is not above the CSI controller's");
    assert(JSON.stringify(runOutputs("foundation-managed-csi-snapshots-forge-verifier")) === JSON.stringify(baseOutputs), "the Forge verifier changes the stack outputs");
    for (const [variantName, registrations] of Object.entries({ base, foundationManaged, foundationManagedAppBucket, tunnel })) {
        assert(!registrations.some(({ pulumiName }) => pulumiName.startsWith("nagare-csi-snapshots")), `${variantName} declares the CSI controller`);
    }
    const allEntries = catalog.foundationManaged.concat(catalog.nixCacheEnabled, catalog.imageEnabled, catalog.cdnEnabled, catalog.adminApiReaderEnabled, deployerEntries, catalog.lifecycleWorkerEnabled, catalog.lifecycleWorkerAdminApiEnabled, contentEntries, bucketEntries, catalog.csiSnapshotsEnabled, catalog.forgeVerifierEnabled);
    const byKey = new Map(allEntries.map((entry) => [entry.key ?? entry.name, entry]));
    assert(byKey.size === allEntries.length, "cloud catalog has duplicate logical keys");
    for (const entry of allEntries) {
        assert(Number.isInteger(entry.layer) && entry.layer >= 0, `invalid layer for ${entry.name}`);
        if (entry.parent === null) continue;
        const parent = byKey.get(entry.parent);
        assert(parent !== undefined && parent.layer < entry.layer,
            `cloud catalog parent must be in an earlier layer: ${entry.name}`);
    }
    assert(image.length === base.length + 2, "image-enabled topology must add the instance component and GCE instance");
    assert(cache.length === base.length + 3, "cache-enabled topology must add its bucket, IAM member, and HMAC key");
    assert(legacyCdn.length === base.length + 14, "legacy-CDN topology registration delta changed");
    assert(managerCdn.length === legacyCdn.length + 6, "Certificate Manager topology must retain the legacy certificate while adding six managed resources");
    assert(JSON.stringify(prepareCdn) === JSON.stringify(managerCdn), "Certificate preparation and activation must retain identical resource membership");
    assert(names(image).has("gcp:compute/instance:Instance::nagare-01"), "image topology omitted the GCE instance");
    assert(names(cache).has("gcp:storage/hmacKey:HmacKey::nagare-nix-cache-hmac"), "cache topology omitted its HMAC credential");
    assert(names(managerCdn).has("gcp:certificatemanager/certificateMap:CertificateMap::nagare-cdn-certificate-map"), "Certificate Manager topology omitted its map");
    console.log("ok");
}

void main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});

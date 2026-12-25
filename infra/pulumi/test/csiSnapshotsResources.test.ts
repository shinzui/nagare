import * as pulumi from "@pulumi/pulumi";

interface RecordedResource {
    type: string;
    name: string;
    inputs: Record<string, unknown>;
}

const resources: RecordedResource[] = [];

function assert(condition: boolean, message: string): void {
    if (!condition) throw new Error(message);
}

function refuses(action: () => unknown): boolean {
    try {
        action();
        return false;
    } catch {
        return true;
    }
}

const config = {
    projectNumber: "123456789012",
    subject: "system:serviceaccount:nagare-csi:pd-controller",
    accountId: "nagare-csi-0123456789abcdef",
    roleSuffix: "0123456789abcdef",
    resourcePrefix: "nagare-csi-0123456789",
};
const email = "nagare-csi-0123456789abcdef@example-project.iam.gserviceaccount.com";

async function main(): Promise<void> {
    await pulumi.runtime.setMocks({
        newResource: (args) => {
            resources.push({ type: args.type, name: args.name, inputs: args.inputs });
            const state: Record<string, unknown> = { ...args.inputs };
            if (args.type === "gcp:serviceaccount/account:Account") {
                state.email = email;
                state.name = `projects/example-project/serviceAccounts/${email}`;
            }
            if (args.type === "gcp:projects/iAMCustomRole:IAMCustomRole") state.name = `projects/example-project/roles/${String(args.inputs.roleId)}`;
            return { id: `${args.name}-id`, state };
        },
        call: (args) => args.inputs,
    });
    const { NagareCsiSnapshots, csiChangeCondition, csiChangePermissions, csiReadPermissions, parseCsiSnapshots, verifiedProjectNumber } =
        await import("../src/components/NagareCsiSnapshots");
    new NagareCsiSnapshots("nagare-csi-snapshots", {
        gcpProject: "example-project",
        projectNumber: "123456789012",
        zone: "us-west1-a",
        instanceName: "nagare-01",
        poolId: "nagare-intranet",
        nodeServiceAccountEmail: "nagare-node@example-project.iam.gserviceaccount.com",
        config,
    });
    // Let every registration and its outputs settle.
    await new Promise((resolve) => setTimeout(resolve, 200));

    const find = (suffix: string): Record<string, unknown> => {
        const found = resources.filter(({ name }) => name === `nagare-csi-snapshots-${suffix}`);
        assert(found.length === 1, `expected one ${suffix}, got ${found.length}`);
        return found[0]?.inputs ?? {};
    };
    assert(resources.length === 8, `the CSI component registered ${resources.length} resources`);
    assert(!resources.some(({ type }) => /key/i.test(type)), "the CSI component creates a key");

    // The exact permissions. A change here is a change to what the controller may do.
    assert(JSON.stringify(csiChangePermissions) === JSON.stringify([
        "compute.disks.create", "compute.disks.createSnapshot", "compute.disks.delete", "compute.disks.setLabels", "compute.disks.use",
        "compute.instances.attachDisk", "compute.instances.detachDisk",
        "compute.snapshots.create", "compute.snapshots.delete", "compute.snapshots.setLabels", "compute.snapshots.useReadOnly",
    ]), "the CSI change permissions moved");
    assert(csiReadPermissions.every((permission) => /\.(get|list)$/.test(permission)), "the project-wide CSI role holds more than reads");
    assert(JSON.stringify(find("change-role").permissions) === JSON.stringify(csiChangePermissions), "the change role differs");
    assert(JSON.stringify(find("read-role").permissions) === JSON.stringify(csiReadPermissions), "the read role differs");

    const change = find("change");
    const condition = change.condition as Record<string, string>;
    assert(change.role === "projects/example-project/roles/nagareCsiChange_0123456789abcdef", "the change grant binds another role");
    assert(condition.expression === csiChangeCondition("example-project", "us-west1-a", "nagare-01", "nagare-csi-0123456789"), "the change grant's condition differs");
    assert(condition.expression.includes('resource.name == "projects/example-project/zones/us-west1-a/instances/nagare-01"'), "the VM is not matched exactly");
    assert(condition.expression.includes('startsWith("projects/example-project/zones/us-west1-a/disks/nagare-csi-0123456789-")'), "disks are not matched by prefix");
    assert(condition.expression.includes('startsWith("projects/example-project/global/snapshots/nagare-csi-0123456789-")'), "snapshots are not matched by prefix");
    assert(!"projects/example-project/zones/us-west1-a/disks/nagare-data".startsWith("projects/example-project/zones/us-west1-a/disks/nagare-csi-0123456789-"), "the shared data disk matches the prefix");
    assert(find("read").condition === undefined, "a list permission cannot be granted under a name condition");
    assert(find("read").role === "projects/example-project/roles/nagareCsiRead_0123456789abcdef", "the read grant binds another role");

    for (const suffix of ["change", "read", "attach-as-node"]) assert(find(suffix).member === `serviceAccount:${email}`, `${suffix} grants another member`);
    const attach = find("attach-as-node");
    assert(attach.serviceAccountId === "projects/example-project/serviceAccounts/nagare-node@example-project.iam.gserviceaccount.com"
        && attach.role === "roles/iam.serviceAccountUser", "actAs reaches further than the node account");
    const federation = find("federation");
    assert(federation.role === "roles/iam.workloadIdentityUser"
        && federation.member === "principal://iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/nagare-intranet/subject/system:serviceaccount:nagare-csi:pd-controller",
        "the account admits another subject");

    assert(parseCsiSnapshots(undefined) === undefined && parseCsiSnapshots(" ") === undefined, "absent config declared a controller");
    assert(JSON.stringify(parseCsiSnapshots(JSON.stringify(config))) === JSON.stringify(config), "the derived config did not round-trip");
    for (const [field, value] of [
        ["subject", "system:serviceaccount:personal:pd-controller"],
        ["projectNumber", "example-project"],
        ["projectNumber", ""],
        ["accountId", "nagare-node"],
        ["resourcePrefix", "nagare"],
        ["roleSuffix", undefined],
    ] as [string, string | undefined][]) {
        assert(refuses(() => parseCsiSnapshots(JSON.stringify({ ...config, [field]: value }))), `accepted ${field}=${String(value)}`);
    }
    assert(verifiedProjectNumber("1", "1") === "1" && refuses(() => verifiedProjectNumber("1", "2")), "another project's number was accepted");
    console.log("ok");
}

void main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});

import * as pulumi from "@pulumi/pulumi";

const resources: { type: string; name: string; inputs: Record<string, unknown> }[] = [];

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
    subject: "system:serviceaccount:nagare-csi:forge-verifier",
    accountId: "nagare-forge-0123456789abcdef",
    roleSuffix: "0123456789abcdef",
};
const email = "nagare-forge-0123456789abcdef@example-project.iam.gserviceaccount.com";

async function main(): Promise<void> {
    await pulumi.runtime.setMocks({
        newResource: (args) => {
            resources.push({ type: args.type, name: args.name, inputs: args.inputs });
            const account = args.type === "gcp:serviceaccount/account:Account" ? { email, name: `projects/example-project/serviceAccounts/${email}` } : {};
            return { id: `${args.name}-id`, state: { ...args.inputs, ...account } };
        },
        call: (args) => args.inputs,
    });
    const { NagareForgeVerifier, parseForgeVerifier } = await import("../src/components/NagareForgeVerifier");
    const { csiReadPermissions } = await import("../src/components/NagareCsiSnapshots");
    new NagareForgeVerifier("nagare-forge-verifier", { gcpProject: "example-project", projectNumber: "123456789012", poolId: "nagare-intranet", config });
    // Let every registration and its outputs settle.
    await new Promise((resolve) => setTimeout(resolve, 200));

    // The verifier is the witness: it reads disks and snapshots, and changes nothing.
    assert(resources.map(({ name }) => name).sort().join(" ") === "nagare-forge-verifier nagare-forge-verifier-federation nagare-forge-verifier-read nagare-forge-verifier-sa", "the verifier registers other resources");
    const inputs = (name: string): Record<string, unknown> => resources.find((resource) => resource.name === `nagare-forge-verifier-${name}`)?.inputs ?? {};
    assert(inputs("read").role === "projects/example-project/roles/nagareCsiRead_0123456789abcdef" && inputs("read").member === `serviceAccount:${email}`, "the verifier holds another role");
    for (const permission of ["compute.disks.list", "compute.snapshots.get"]) assert(csiReadPermissions.includes(permission), `the read role lacks ${permission}`);
    assert(inputs("federation").role === "roles/iam.workloadIdentityUser"
        && inputs("federation").member === "principal://iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/nagare-intranet/subject/system:serviceaccount:nagare-csi:forge-verifier",
        "the account admits another subject");

    assert(parseForgeVerifier(undefined) === undefined, "absent config declared a verifier");
    assert(JSON.stringify(parseForgeVerifier(JSON.stringify(config))) === JSON.stringify(config), "the derived config did not round-trip");
    for (const [field, value] of [["subject", "system:serviceaccount:nagare-csi:pd-controller"], ["projectNumber", "x"], ["accountId", "nagare-csi-0123456789abcdef"], ["roleSuffix", ""]]) {
        assert(refuses(() => parseForgeVerifier(JSON.stringify({ ...config, [field]: value }))), `accepted ${field}=${value}`);
    }
    console.log("ok");
}

void main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});

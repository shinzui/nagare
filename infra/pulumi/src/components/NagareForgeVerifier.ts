import * as pulumi from "@pulumi/pulumi";
import * as gcp from "@pulumi/gcp";
import { shouldDeclareResource } from "../resourceDeclarations";
import { workloadIdentityPrincipal } from "./NagareWorkloadIdentity";

// EP-300: the keyless Google identity of the verifier that proves restored disks to Kotei's
// Forge. It is apart from the disk driver's, which creates and deletes those disks and so
// must not also be the witness. It holds the driver's read role and nothing else: the
// metadata of the project's disks and snapshots, never their contents.

export interface ForgeVerifierConfig {
    projectNumber: string;
    subject: string;
    accountId: string;
    roleSuffix: string;
}

export interface NagareForgeVerifierArgs {
    gcpProject: string;
    projectNumber: pulumi.Input<string>;
    poolId: string;
    config: ForgeVerifierConfig;
}

export const forgeVerifierSubject = "system:serviceaccount:nagare-csi:forge-verifier";

export function parseForgeVerifier(raw: string | undefined): ForgeVerifierConfig | undefined {
    if (raw === undefined || raw.trim() === "") return undefined;
    const value = JSON.parse(raw) as Record<string, unknown> | null;
    const text = (field: string, pattern: RegExp): string => {
        const found = value === null || typeof value !== "object" ? undefined : value[field];
        if (typeof found !== "string" || !pattern.test(found)) throw new Error(`nagare:forgeVerifier has an invalid ${field}`);
        return found;
    };
    const subject = text("subject", /^system:serviceaccount:/);
    if (subject !== forgeVerifierSubject) throw new Error(`nagare:forgeVerifier may only admit ${forgeVerifierSubject}`);
    return {
        projectNumber: text("projectNumber", /^[1-9][0-9]*$/),
        subject,
        accountId: text("accountId", /^nagare-forge-[0-9a-f]{16}$/),
        roleSuffix: text("roleSuffix", /^[0-9a-f]{16}$/),
    };
}

export class NagareForgeVerifier extends pulumi.ComponentResource {
    constructor(name: string, args: NagareForgeVerifierArgs, opts?: pulumi.ComponentResourceOptions) {
        super("nagare:env:NagareForgeVerifier", name, {}, opts);
        const { gcpProject, config } = args;
        const declare = (type: string, suffix: string) => shouldDeclareResource(type, `${name}-${suffix}`);
        const email = `${config.accountId}@${gcpProject}.iam.gserviceaccount.com`;

        const account = declare("gcp:serviceaccount/account:Account", "sa") ? new gcp.serviceaccount.Account(`${name}-sa`, {
            project: gcpProject,
            accountId: config.accountId,
            displayName: "Nagare Forge disk verifier",
            description: config.subject,
        }, { parent: this }) : undefined;

        if (declare("gcp:projects/iAMMember:IAMMember", "read")) new gcp.projects.IAMMember(`${name}-read`, {
            project: gcpProject,
            role: `projects/${gcpProject}/roles/nagareCsiRead_${config.roleSuffix}`,
            member: pulumi.interpolate`serviceAccount:${account?.email ?? email}`,
        }, { parent: this });
        if (declare("gcp:serviceaccount/iAMMember:IAMMember", "federation")) new gcp.serviceaccount.IAMMember(`${name}-federation`, {
            serviceAccountId: account?.name ?? `projects/${gcpProject}/serviceAccounts/${email}`,
            role: "roles/iam.workloadIdentityUser",
            member: pulumi.output(args.projectNumber).apply((number) => {
                if (number !== config.projectNumber) throw new Error(`nagare:forgeVerifier names project number ${config.projectNumber}, but the selected project's number is ${number}`);
                return workloadIdentityPrincipal(number, args.poolId, config.subject);
            }),
        }, { parent: this });

        this.registerOutputs({});
    }
}

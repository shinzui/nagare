import * as pulumi from "@pulumi/pulumi";
import * as gcp from "@pulumi/gcp";
import { shouldDeclareResource } from "../resourceDeclarations";
import { workloadIdentityPrincipal } from "./NagareWorkloadIdentity";

// EP-299 M1: the keyless Google identity of the Persistent Disk CSI controller.
//
// The node account is not reused: every pod on the node reaches it through the
// metadata server. The controller gets its own account, which admits exactly one
// federated subject, `system:serviceaccount:nagare-csi:pd-controller`, and no key.
//
// The permissions are the Compute calls the pinned driver (v1.29.1) makes when it runs
// with zonal disks and standard snapshots only: no resizer, images, regional disks,
// data cache or disk conversion. They are two roles because IAM cannot condition all of them:
//
//  - the change role holds every mutation, conditioned on this context's VM and on disk
//    and snapshot names with this context's prefix. The driver names a disk and a snapshot
//    after the name its sidecar chooses, so the sidecars run with the same prefix;
//  - the read role is project-wide. List permissions are checked on the project and
//    operations have no resource name, so a name condition would refuse them. It shows
//    the metadata of every disk, snapshot and VM in the project, never their contents.
//
// `compute.instances.detachDisk` names only the VM, so the controller could detach any
// disk of this context's VM, the shared data disk included; it cannot delete, attach or
// snapshot a disk outside its prefix. Attaching to a VM that runs as a service account
// needs `iam.serviceAccounts.actAs` on that account, granted on the node account alone.

export interface CsiSnapshotsConfig {
    projectNumber: string;
    subject: string;
    accountId: string;
    roleSuffix: string;
    resourcePrefix: string;
}

export interface NagareCsiSnapshotsArgs {
    gcpProject: string;
    projectNumber: pulumi.Input<string>;
    zone: string;
    instanceName: string;
    poolId: string;
    nodeServiceAccountEmail: pulumi.Input<string>;
    config: CsiSnapshotsConfig;
}

export const csiControllerSubject = "system:serviceaccount:nagare-csi:pd-controller";

export const csiChangePermissions = [
    "compute.disks.create",
    "compute.disks.createSnapshot",
    "compute.disks.delete",
    "compute.disks.setLabels",
    "compute.disks.use",
    "compute.instances.attachDisk",
    "compute.instances.detachDisk",
    "compute.snapshots.create",
    "compute.snapshots.delete",
    "compute.snapshots.setLabels",
    "compute.snapshots.useReadOnly",
];

export const csiReadPermissions = [
    "compute.disks.get",
    "compute.disks.list",
    "compute.globalOperations.get",
    "compute.instances.get",
    "compute.snapshots.get",
    "compute.snapshots.list",
    "compute.zoneOperations.get",
    "compute.zones.list",
];

// Only this VM, and only disks and snapshots whose names have this context's prefix.
export function csiChangeCondition(project: string, zone: string, instanceName: string, resourcePrefix: string): string {
    return [
        `(resource.type == "compute.googleapis.com/Instance" && resource.name == "projects/${project}/zones/${zone}/instances/${instanceName}")`,
        `(resource.type == "compute.googleapis.com/Disk" && resource.name.startsWith("projects/${project}/zones/${zone}/disks/${resourcePrefix}-"))`,
        `(resource.type == "compute.googleapis.com/Snapshot" && resource.name.startsWith("projects/${project}/global/snapshots/${resourcePrefix}-"))`,
    ].join(" || ");
}

export function parseCsiSnapshots(raw: string | undefined): CsiSnapshotsConfig | undefined {
    if (raw === undefined || raw.trim() === "") return undefined;
    const value = JSON.parse(raw) as Record<string, unknown> | null;
    const text = (field: string, pattern: RegExp): string => {
        const found = value === null || typeof value !== "object" ? undefined : value[field];
        if (typeof found !== "string" || !pattern.test(found)) throw new Error(`nagare:csiSnapshots has an invalid ${field}`);
        return found;
    };
    const subject = text("subject", /^system:serviceaccount:/);
    if (subject !== csiControllerSubject) throw new Error(`nagare:csiSnapshots may only admit ${csiControllerSubject}`);
    return {
        projectNumber: text("projectNumber", /^[1-9][0-9]*$/),
        subject,
        accountId: text("accountId", /^nagare-csi-[0-9a-f]{16}$/),
        roleSuffix: text("roleSuffix", /^[0-9a-f]{16}$/),
        resourcePrefix: text("resourcePrefix", /^nagare-csi-[0-9a-f]{10}$/),
    };
}

// The context's recorded number must be the project's own: a pool in another project
// would trust another cluster.
export function verifiedProjectNumber(actual: string, recorded: string): string {
    if (actual !== recorded) throw new Error(`nagare:csiSnapshots names project number ${recorded}, but the selected project's number is ${actual}`);
    return actual;
}

export class NagareCsiSnapshots extends pulumi.ComponentResource {
    constructor(name: string, args: NagareCsiSnapshotsArgs, opts?: pulumi.ComponentResourceOptions) {
        super("nagare:env:NagareCsiSnapshots", name, {}, opts);
        const { gcpProject, config } = args;
        const declare = (type: string, suffix: string) => shouldDeclareResource(type, `${name}-${suffix}`);
        const projectNumber = pulumi.output(args.projectNumber).apply((number) => verifiedProjectNumber(number, config.projectNumber));

        const account = declare("gcp:serviceaccount/account:Account", "sa") ? new gcp.serviceaccount.Account(`${name}-sa`, {
            project: gcpProject,
            accountId: config.accountId,
            displayName: "Nagare persistent disk CSI controller",
            description: config.subject,
        }, { parent: this }) : undefined;
        const email = account?.email ?? pulumi.output(`${config.accountId}@${gcpProject}.iam.gserviceaccount.com`);
        const accountName = account?.name ?? pulumi.output(`projects/${gcpProject}/serviceAccounts/${config.accountId}@${gcpProject}.iam.gserviceaccount.com`);
        const member = pulumi.interpolate`serviceAccount:${email}`;

        const role = (suffix: string, id: string, title: string, description: string, permissions: string[]) => {
            const roleId = `${id}_${config.roleSuffix}`;
            const declared = declare("gcp:projects/iAMCustomRole:IAMCustomRole", suffix) ? new gcp.projects.IAMCustomRole(`${name}-${suffix}`, {
                project: gcpProject,
                roleId,
                title,
                description,
                permissions,
            }, { parent: this }) : undefined;
            return declared?.name ?? pulumi.output(`projects/${gcpProject}/roles/${roleId}`);
        };
        const changeRole = role("change-role", "nagareCsiChange", "Nagare CSI disk changes",
            "Zonal disk and snapshot changes; granted only with a VM and name-prefix condition.", csiChangePermissions);
        const readRole = role("read-role", "nagareCsiRead", "Nagare CSI disk reads",
            "Project-wide disk, snapshot, VM and operation metadata.", csiReadPermissions);

        if (declare("gcp:projects/iAMMember:IAMMember", "change")) new gcp.projects.IAMMember(`${name}-change`, {
            project: gcpProject,
            role: changeRole,
            member,
            condition: {
                title: "nagare-csi-own-resources",
                description: "This context's VM, and disks and snapshots with its prefix.",
                expression: csiChangeCondition(gcpProject, args.zone, args.instanceName, config.resourcePrefix),
            },
        }, { parent: this });
        if (declare("gcp:projects/iAMMember:IAMMember", "read")) new gcp.projects.IAMMember(`${name}-read`, {
            project: gcpProject,
            role: readRole,
            member,
        }, { parent: this });
        if (declare("gcp:serviceaccount/iAMMember:IAMMember", "attach-as-node")) new gcp.serviceaccount.IAMMember(`${name}-attach-as-node`, {
            serviceAccountId: pulumi.interpolate`projects/${gcpProject}/serviceAccounts/${args.nodeServiceAccountEmail}`,
            role: "roles/iam.serviceAccountUser",
            member,
        }, { parent: this });
        if (declare("gcp:serviceaccount/iAMMember:IAMMember", "federation")) new gcp.serviceaccount.IAMMember(`${name}-federation`, {
            serviceAccountId: accountName,
            role: "roles/iam.workloadIdentityUser",
            member: projectNumber.apply((number) => workloadIdentityPrincipal(number, args.poolId, config.subject)),
        }, { parent: this });

        this.registerOutputs({});
    }
}

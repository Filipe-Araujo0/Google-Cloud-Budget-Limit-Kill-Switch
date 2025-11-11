# Google Cloud Billing Kill Switch

This script deploys a system that automatically disables billing for **all** projects in a Google Cloud billing account when a certain budget is exceeded.

## Prerequisites

-   A Google Cloud project.
-   A Google Cloud billing account.
-   The `gcloud` CLI configured with a profile that has sufficient permissions (e.g., "Owner" or "Billing Administrator").

## Setup

1.  Upload the `deploy_killswitch_v2.sh` script to your Google Cloud Shell instance.
2.  Make the script executable:
    ```bash
    chmod +x deploy_killswitch_v2.sh
    ```

## How to Use

Run the following command, replacing the example values:

```bash
./deploy_killswitch_v2.sh --project-id=<YOUR_PROJECT_ID> --billing-account=<YOUR_BILLING_ACCOUNT_ID> --budget-amount-units=<BUDGET_AMOUNT>
```

-   `--project-id`: The ID of the project where the Cloud Function will be deployed.
-   `--billing-account`: Your billing account ID (format: `AAAAAA-BBBBBB-CCCCCC`).
-   `--budget-amount-units`: The budget amount that, when reached, will trigger the kill switch.

## ⚠️ WARNING ⚠️

This script is **destructive**. When triggered, it will **disable billing for all projects** associated with the billing account, which can **interrupt production services**. Use with extreme caution.

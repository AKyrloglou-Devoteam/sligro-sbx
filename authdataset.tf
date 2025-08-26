module "dataset" {
  source = "terraform-google-modules/bigquery/google"


  dataset_id                  = "example_dataset"
  dataset_name                = "example_dataset"
  description                 = "example description"
  project_id                  = var.gcp_project_id
  location                    = var.gcp_region

  access = [] # pass empty not to conflict with below
}

module "add_authorization" {
  source = "terraform-google-modules/bigquery/google//modules/authorization"


  dataset_id = module.dataset.bigquery_dataset.dataset_id
  project_id = module.dataset.bigquery_dataset.project

  roles = [
    {
      role           = "roles/bigquery.dataViewer"
      user_by_email = google_service_account.sql_load_sa.email
    }
  ]

#   authorized_views = [
#     {
#       project_id = var.gcp_project_id
#       dataset_id = "sandbox_dataset"
#       table_id   = "sligro-sbx.sandbox_dataset.SalesOrders"
#     }
#   ]
  authorized_datasets = [
    {
      project_id = var.gcp_project_id
      dataset_id = "sandbox_dataset"
    }
  ]
}
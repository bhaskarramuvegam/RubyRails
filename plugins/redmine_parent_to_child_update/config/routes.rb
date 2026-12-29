# config/routes.rb

RedmineApp::Application.routes.draw do
  namespace :redmine_parent_to_child_update do
    resources :child_issues, only: [] do
      collection do
        get :get_trackers, path: 'trackers/:issue_id'
        get :get_required_fields, path: 'required_fields/:issue_id'
        post :create_child, path: 'create/:issue_id'
        get :list_children, path: 'children/:issue_id'
        post :auto_create_dev_test, path: 'auto_dev_test/:issue_id'
      end
    end
  end
end

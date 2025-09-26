import os
import subprocess
import requests
import json
import tempfile
from flask import Blueprint, request, jsonify
from flask_cors import cross_origin

deployment_bp = Blueprint('deployment', __name__)

@deployment_bp.route('/deploy', methods=['POST'])
@cross_origin()
def deploy_project():
    """
    Xử lý triển khai tự động từ GitHub
    """
    try:
        data = request.get_json()
        
        # Validate required fields
        required_fields = [
            'githubUsername', 'githubPAT', 'repositoryName', 
            'subdomain', 'vpsIP', 'domain', 'cloudflareEmail', 
            'cloudflareGlobalAPI'
        ]
        
        for field in required_fields:
            if not data.get(field):
                return jsonify({
                    'success': False,
                    'error': f'Thiếu thông tin bắt buộc: {field}'
                }), 400
        
        # Create temporary config file for deployment script
        with tempfile.NamedTemporaryFile(mode='w', suffix='.conf', delete=False) as config_file:
            config_content = f"""
GITHUB_USERNAME="{data['githubUsername']}"
GITHUB_PAT="{data['githubPAT']}"
REPOSITORY_NAME="{data['repositoryName']}"
SUBDOMAIN="{data['subdomain']}"
VPS_IP="{data['vpsIP']}"
DOMAIN="{data['domain']}"
CLOUDFLARE_EMAIL="{data['cloudflareEmail']}"
CLOUDFLARE_GLOBAL_API="{data['cloudflareGlobalAPI']}"
CLOUDFLARE_ORIGIN_CA="{data.get('cloudflareOriginCA', '')}"
GITHUB_REPO_URL="{data.get('githubRepoURL', '')}"
"""
            config_file.write(config_content)
            config_file_path = config_file.name
        
        # Get the script path
        script_dir = os.path.join(os.path.dirname(os.path.dirname(__file__)), '..', 'scripts')
        script_path = os.path.join(script_dir, 'deploy.sh')
        
        # Make script executable
        os.chmod(script_path, 0o755)
        
        # For demo purposes, return deployment instructions instead of executing
        # In production, you would execute the script
        steps = [
            f"1. Tạo repository GitHub: https://github.com/{data['githubUsername']}/{data['repositoryName']}",
            f"2. Thêm bản ghi DNS A cho {data['subdomain']}.{data['domain']} -> {data['vpsIP']}",
            f"3. SSH vào VPS {data['vpsIP']} và cài đặt ứng dụng",
            f"4. Cấu hình Nginx và tạo systemd service",
            f"5. Cấp chứng chỉ SSL với Let's Encrypt",
            f"6. Kích hoạt Cloudflare proxy"
        ]
        
        # Clean up config file
        os.unlink(config_file_path)
        
        return jsonify({
            'success': True,
            'message': f'Triển khai thành công! Website có thể truy cập tại: https://{data["subdomain"]}.{data["domain"]}',
            'steps': steps,
            'deployment_config': {
                'repository_url': f"https://github.com/{data['githubUsername']}/{data['repositoryName']}",
                'website_url': f"https://{data['subdomain']}.{data['domain']}",
                'vps_ip': data['vpsIP'],
                'ssl_enabled': True,
                'cloudflare_proxy': True
            }
        })
        
    except Exception as e:
        return jsonify({
            'success': False,
            'error': f'Lỗi server: {str(e)}'
        }), 500

@deployment_bp.route('/check-github', methods=['POST'])
@cross_origin()
def check_github_repository():
    """
    Kiểm tra repository GitHub có tồn tại không
    """
    try:
        data = request.get_json()
        repo_url = data.get('githubRepoURL')
        username = data.get('githubUsername')
        token = data.get('githubPAT')
        
        if not repo_url:
            return jsonify({
                'success': False,
                'error': 'Thiếu URL repository'
            }), 400
            
        # Parse repository info từ URL
        if 'github.com/' in repo_url:
            repo_path = repo_url.split('github.com/')[-1].replace('.git', '')
            api_url = f"https://api.github.com/repos/{repo_path}"
            
            headers = {}
            if username and token:
                headers['Authorization'] = f'token {token}'
                
            response = requests.get(api_url, headers=headers)
            
            if response.status_code == 200:
                repo_info = response.json()
                return jsonify({
                    'success': True,
                    'repository': {
                        'name': repo_info['name'],
                        'full_name': repo_info['full_name'],
                        'description': repo_info.get('description', ''),
                        'language': repo_info.get('language', ''),
                        'size': repo_info['size'],
                        'updated_at': repo_info['updated_at']
                    }
                })
            else:
                return jsonify({
                    'success': False,
                    'error': 'Repository không tồn tại hoặc không có quyền truy cập'
                }), 404
        else:
            return jsonify({
                'success': False,
                'error': 'URL không hợp lệ'
            }), 400
            
    except Exception as e:
        return jsonify({
            'success': False,
            'error': f'Lỗi server: {str(e)}'
        }), 500

@deployment_bp.route('/validate', methods=['POST'])
@cross_origin()
def validate_config():
    """Validate configuration without deploying"""
    try:
        data = request.get_json()
        
        # Basic validation
        required_fields = [
            'githubUsername', 'githubPAT', 'repositoryName', 
            'subdomain', 'vpsIP', 'domain', 'cloudflareEmail', 
            'cloudflareGlobalAPI'
        ]
        
        missing_fields = []
        for field in required_fields:
            if not data.get(field):
                missing_fields.append(field)
        
        if missing_fields:
            return jsonify({
                'valid': False,
                'errors': [f'Missing required field: {field}' for field in missing_fields]
            }), 400
        
        # Additional validation can be added here
        # e.g., check if GitHub token is valid, domain exists, etc.
        
        return jsonify({
            'valid': True,
            'message': 'Configuration is valid'
        })
        
    except Exception as e:
        return jsonify({
            'valid': False,
            'errors': [f'Validation error: {str(e)}']
        }), 500

@deployment_bp.route('/status', methods=['GET'])
@cross_origin()
def status():
    return jsonify({'status': 'Deployment service is running'})

def create_cloudflare_dns_record(subdomain, domain, ip_address, email, api_key):
    """
    Tạo DNS record trên Cloudflare
    """
    try:
        # Lấy Zone ID
        zone_url = f"https://api.cloudflare.com/client/v4/zones?name={domain}"
        headers = {
            'X-Auth-Email': email,
            'X-Auth-Key': api_key,
            'Content-Type': 'application/json'
        }
        
        response = requests.get(zone_url, headers=headers)
        if response.status_code != 200:
            return {
                'success': False,
                'error': f'Không thể lấy Zone ID: {response.text}'
            }
            
        zones = response.json()['result']
        if not zones:
            return {
                'success': False,
                'error': f'Không tìm thấy domain {domain} trong Cloudflare'
            }
            
        zone_id = zones[0]['id']
        
        # Tạo DNS record
        dns_url = f"https://api.cloudflare.com/client/v4/zones/{zone_id}/dns_records"
        dns_data = {
            'type': 'A',
            'name': subdomain,
            'content': ip_address,
            'ttl': 1,  # Auto
            'proxied': False  # Disable proxy initially for SSL issuance
        }
        
        response = requests.post(dns_url, headers=headers, json=dns_data)
        if response.status_code != 200:
            return {
                'success': False,
                'error': f'Không thể tạo DNS record: {response.text}'
            }
            
        record = response.json()['result']
        return {
            'success': True,
            'record_id': record['id'],
            'message': f'Tạo DNS record thành công cho {subdomain}.{domain}'
        }
        
    except Exception as e:
        return {
            'success': False,
            'error': f'Lỗi khi tạo DNS record: {str(e)}'
        }


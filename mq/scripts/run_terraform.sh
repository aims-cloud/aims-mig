#!/bin/bash

# Terraform 실행 스크립트 (개선된 디렉토리 기반 로직)
# Usage: ./run_terraform.sh [plan|apply|destroy] [options]

set -e  # 에러 발생 시 스크립트 종료

# 색상 정의
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 로깅 함수
log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# 도움말 함수
show_help() {
    cat << EOF
Terraform 실행 스크립트 (개선된 버전)

사용법:
    ./run_terraform.sh <command> [options]

Commands:
    plan      - 새 디렉토리 생성 후 plan 실행
    apply     - 기존 디렉토리에서 apply 실행
    destroy   - 기존 디렉토리에서 destroy 실행
    clean     - 생성된 인스턴스 디렉토리 정리
    reset     - Terraform 상태 완전 초기화
    status    - 현재 상태 및 디렉토리 정보 확인
    help      - 이 도움말 표시

작업 흐름:
    1. plan    -> 새 디렉토리 생성 및 plan 실행
    2. apply   -> plan에서 생성된 디렉토리로 이동하여 apply 실행
    3. destroy -> apply에서 사용된 디렉토리에서 destroy 실행

Options:
    -v, --var-file <file>    - 변수 파일 지정 (기본값: terraform.tfvars)
    -o, --output <file>      - Plan 출력 파일 지정 (plan 명령어에만 적용)
    -f, --force              - 확인 없이 강제 실행 (destroy에만 적용)
    -h, --help               - 도움말 표시

Examples:
    ./run_terraform.sh plan                    # 새 디렉토리에서 plan
    ./run_terraform.sh apply                   # 기존 디렉토리에서 apply
    ./run_terraform.sh destroy                 # 기존 디렉토리에서 destroy
    ./run_terraform.sh clean                   # 디렉토리 정리

EOF
}

# 기본 설정
COMMAND=""
VAR_FILE="terraform.tfvars"
PLAN_OUTPUT=""
FORCE_MODE=false
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
ORIGINAL_DIR=$(pwd)

# 인수 파싱
while [[ $# -gt 0 ]]; do
    case $1 in
        plan|apply|destroy|clean|reset|status|help)
            COMMAND="$1"
            shift
            ;;
        -v|--var-file)
            VAR_FILE="$2"
            shift 2
            ;;
        -o|--output)
            PLAN_OUTPUT="$2"
            shift 2
            ;;
        -f|--force)
            FORCE_MODE=true
            shift
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            log_error "알 수 없는 옵션: $1"
            show_help
            exit 1
            ;;
    esac
done

# 명령어가 지정되지 않은 경우
if [[ -z "$COMMAND" ]]; then
    log_error "명령어를 지정해주세요."
    show_help
    exit 1
fi

# 필수 파일 검증
validate_files() {
    local required_files=("provider.tf" "variables.tf" "main.tf")
    
    for file in "${required_files[@]}"; do
        if [[ ! -f "$ORIGINAL_DIR/$file" ]]; then
            log_error "필수 파일이 누락되었습니다: $file"
            exit 1
        fi
    done
    
    if [[ ! -f "$ORIGINAL_DIR/$VAR_FILE" ]]; then
        log_warning "변수 파일이 존재하지 않습니다: $VAR_FILE"
        log_info "기본 변수값으로 진행합니다."
        VAR_FILE=""
    fi
}

# 인스턴스 이름 추출 (tfvars 파일에서)
get_instance_name() {
    local instance_name=""
    local var_file_path="$ORIGINAL_DIR/$VAR_FILE"
    
    if [[ -n "$VAR_FILE" && -f "$var_file_path" ]]; then
        # 다양한 형태의 instance_name 추출 시도
        instance_name=$(grep -E '^[[:space:]]*instance_name[[:space:]]*=' "$var_file_path" | \
                       sed -E 's/^[[:space:]]*instance_name[[:space:]]*=[[:space:]]*"([^"]*)".*$/\1/' | \
                       head -n1)
        
        # 따옴표 없는 형태도 시도
        if [[ -z "$instance_name" ]]; then
            instance_name=$(grep -E '^[[:space:]]*instance_name[[:space:]]*=' "$var_file_path" | \
                           sed -E 's/^[[:space:]]*instance_name[[:space:]]*=[[:space:]]*([^[:space:]]+).*$/\1/' | \
                           head -n1)
        fi
    fi
    
    # 기본값 설정
    if [[ -z "$instance_name" ]]; then
        instance_name="terraform-instance"
    fi
    
    echo "$instance_name"
}

# 작업 디렉토리 생성 (plan용)
create_work_directory() {
    local instance_name="$1"
    local work_dir="$ORIGINAL_DIR/$instance_name"
    
    if [[ -d "$work_dir" ]]; then
        log_warning "기존 디렉토리가 존재합니다: $work_dir" >&2
        read -p "기존 디렉토리를 삭제하고 새로 생성하시겠습니까? (y/N): " -n 1 -r >&2
        echo "" >&2
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            rm -rf "$work_dir"
            log_info "기존 디렉토리 삭제됨" >&2
        else
            log_error "작업을 취소합니다." >&2
            exit 1
        fi
    fi
    
    # 새 디렉토리 생성
    mkdir -p "$work_dir"
    log_info "작업 디렉토리 생성: $work_dir" >&2
    
    # 필요한 파일들 복사
    copy_terraform_files "$work_dir"
    
    echo "$work_dir"
}

# 기존 작업 디렉토리 확인 (apply/destroy용)
find_work_directory() {
    local instance_name="$1"
    local work_dir="$ORIGINAL_DIR/$instance_name"
    
    if [[ ! -d "$work_dir" ]]; then
        log_error "작업 디렉토리가 존재하지 않습니다: $work_dir" >&2
        log_error "먼저 'plan' 명령을 실행하여 디렉토리를 생성하세요." >&2
        exit 1
    fi
    
    # terraform 상태 파일 존재 확인
    if [[ ! -f "$work_dir/.terraform.lock.hcl" ]]; then
        log_error "Terraform이 초기화되지 않은 디렉토리입니다: $work_dir" >&2
        log_error "먼저 'plan' 명령을 실행하세요." >&2
        exit 1
    fi
    
    log_info "기존 작업 디렉토리 사용: $work_dir" >&2
    echo "$work_dir"
}

# Terraform 파일들 복사
copy_terraform_files() {
    local target_dir="$1"
    
    # logs 디렉토리 생성
    mkdir -p "$target_dir/logs"
    log_info "logs 디렉토리 생성됨" >&2
    
    # 메인 Terraform 파일들 복사
    cp "$ORIGINAL_DIR"/*.tf "$target_dir/"
    
    # modules 디렉토리 복사
    if [[ -d "$ORIGINAL_DIR/modules" ]]; then
        cp -r "$ORIGINAL_DIR/modules" "$target_dir/"
        log_info "modules 디렉토리 복사됨" >&2
    fi
    
    # credentials.json 복사
    if [[ -f "$ORIGINAL_DIR/credentials.json" ]]; then
        cp "$ORIGINAL_DIR/credentials.json" "$target_dir/"
        log_info "credentials.json 복사됨" >&2
    fi
    
    # terraform.tfvars 복사 (또는 지정된 변수 파일)
    if [[ -n "$VAR_FILE" && -f "$ORIGINAL_DIR/$VAR_FILE" ]]; then
        cp "$ORIGINAL_DIR/$VAR_FILE" "$target_dir/"
        log_info "변수 파일 복사됨: $VAR_FILE" >&2
    fi
    
    # user_data 파일 복사 (있는 경우)
    for file in "$ORIGINAL_DIR"/*.ps1 "$ORIGINAL_DIR"/*.sh; do
        if [[ -f "$file" ]]; then
            cp "$file" "$target_dir/"
            log_info "스크립트 파일 복사됨: $(basename "$file")" >&2
        fi
    done
}

# total.log에 실행 히스토리 기록
log_to_total() {
    local operation="$1"
    local work_dir="$2"
    local total_log="$work_dir/logs/total.log"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    
    echo "[$timestamp] $operation" >> "$total_log"
}

# 로그 파일 헤더 생성
create_log_header() {
    local log_file="$1"
    local operation="$2"
    local instance_name="$3"
    local work_dir="$4"
    
    cat > "$log_file" << EOF
=================================================
Terraform $operation Log
=================================================
Instance Name: $instance_name
Work Directory: $work_dir
Original Directory: $ORIGINAL_DIR
Timestamp: $(date)
User: $(whoami)
Host: $(hostname)
Terraform Version: $(terraform version | head -n1)
Var File: $VAR_FILE
=================================================

EOF
    
    # 환경 정보 추가
    echo "Environment Information:" >> "$log_file"
    echo "- OS: $(uname -s)" >> "$log_file"
    echo "- Architecture: $(uname -m)" >> "$log_file"
    echo "- Shell: $SHELL" >> "$log_file"
    echo "" >> "$log_file"
}

# Terraform Plan 실행 (새 디렉토리에서)
terraform_plan() {
    local instance_name
    local work_dir
    local plan_log_file
    local plan_output_file
    
    instance_name=$(get_instance_name)
    work_dir=$(create_work_directory "$instance_name")
    
    # 작업 디렉토리로 이동
    cd "$work_dir"
    
    plan_log_file="logs/plan.log"
    plan_output_file="${PLAN_OUTPUT:-plan.tfplan}"
    
    log_info "Terraform Plan 실행 중..."
    log_info "인스턴스 이름: $instance_name"
    log_info "작업 디렉토리: $work_dir"
    log_info "Plan 로그 파일: $work_dir/$plan_log_file"
    log_info "Plan 출력 파일: $work_dir/$plan_output_file"
    
    # total.log에 실행 기록
    log_to_total "plan" "$work_dir"
    
    # 로그 파일 헤더 작성
    create_log_header "$plan_log_file" "Plan" "$instance_name" "$work_dir"
    echo "Plan Output: $plan_output_file" >> "$plan_log_file"
    echo "" >> "$plan_log_file"
    
    # Terraform 초기화
    log_info "Terraform 초기화 중..."
    if terraform init 2>&1 | tee -a "$plan_log_file"; then
        log_success "Terraform 초기화 완료"
    else
        log_error "Terraform 초기화 실패"
        cd "$ORIGINAL_DIR"
        exit 1
    fi
    
    # Terraform plan 실행
    local terraform_cmd="terraform plan"
    if [[ -n "$VAR_FILE" ]]; then
        terraform_cmd+=" -var-file=\"$VAR_FILE\""
    fi
    terraform_cmd+=" -out=\"$plan_output_file\""
    
    log_info "실행 명령어: $terraform_cmd"
    echo "Command: $terraform_cmd" >> "$plan_log_file"
    echo "" >> "$plan_log_file"
    
    if eval "$terraform_cmd" 2>&1 | tee -a "$plan_log_file"; then
        log_success "Terraform Plan 완료"
        
        echo ""
        log_info "=== Plan 요약 정보 ==="
        log_info "작업 디렉토리: $work_dir"
        log_info "Plan 파일: $work_dir/$plan_output_file"
        log_info "로그 파일: $work_dir/$plan_log_file"
        
        # Plan 결과 요약
        if grep -q "Plan:" "$plan_log_file"; then
            local plan_summary=$(grep "Plan:" "$plan_log_file" | tail -1)
            log_info "변경 사항: $plan_summary"
        fi
        
        echo ""
        log_success "Plan이 성공적으로 완료되었습니다."
        log_info "Apply를 실행하려면: ./run_terraform.sh apply"
        
    else
        log_error "Terraform Plan 실패"
        log_error "오류 로그 확인: $work_dir/$plan_log_file"
        cd "$ORIGINAL_DIR"
        exit 1
    fi
    
    # 원래 디렉토리로 돌아가기
    cd "$ORIGINAL_DIR"
}

# Terraform Apply 실행 (기존 디렉토리에서)
terraform_apply() {
    local instance_name
    local work_dir
    local apply_log_file
    
    instance_name=$(get_instance_name)
    work_dir=$(find_work_directory "$instance_name")
    
    # 작업 디렉토리로 이동
    cd "$work_dir"
    
    apply_log_file="logs/apply.log"
    
    log_info "Terraform Apply 실행 중..."
    log_info "인스턴스 이름: $instance_name"
    log_info "작업 디렉토리: $work_dir"
    log_info "Apply 로그 파일: $work_dir/$apply_log_file"
    
    # total.log에 실행 기록
    log_to_total "apply" "$work_dir"
    
    # 로그 파일 헤더 작성
    create_log_header "$apply_log_file" "Apply" "$instance_name" "$work_dir"
    
    # Terraform apply 실행
    local terraform_cmd="terraform apply -auto-approve"
    if [[ -n "$VAR_FILE" ]]; then
        terraform_cmd+=" -var-file=\"$VAR_FILE\""
    fi
    
    log_info "실행 명령어: $terraform_cmd"
    echo "Command: $terraform_cmd" >> "$apply_log_file"
    echo "" >> "$apply_log_file"
    
    if eval "$terraform_cmd" 2>&1 | tee -a "$apply_log_file"; then
        log_success "Terraform Apply 완료"
        
        # Apply 후 출력 정보 표시
        echo ""
        log_info "=== 생성된 리소스 정보 ==="
        terraform output
        
        echo ""
        log_info "=== Apply 요약 정보 ==="
        log_info "작업 디렉토리: $work_dir"
        log_info "Apply 로그 파일: $work_dir/$apply_log_file"
        log_info "상태 파일: $work_dir/terraform.tfstate"
        
        echo ""
        log_success "Apply가 성공적으로 완료되었습니다."
        log_info "Destroy를 실행하려면: ./run_terraform.sh destroy"
        
    else
        log_error "Terraform Apply 실패"
        log_error "오류 로그 확인: $work_dir/$apply_log_file"
        cd "$ORIGINAL_DIR"
        exit 1
    fi
    
    # 원래 디렉토리로 돌아가기
    cd "$ORIGINAL_DIR"
}

# Terraform Destroy 실행 (기존 디렉토리에서)
terraform_destroy() {
    local instance_name
    local work_dir
    local destroy_log_file
    
    instance_name=$(get_instance_name)
    work_dir=$(find_work_directory "$instance_name")
    
    # 작업 디렉토리로 이동
    cd "$work_dir"
    
    destroy_log_file="logs/destroy.log"
    
    log_warning "Terraform Destroy 실행 중..."
    log_info "인스턴스 이름: $instance_name"
    log_info "작업 디렉토리: $work_dir"
    log_info "Destroy 로그 파일: $work_dir/$destroy_log_file"
    
    # 강제 모드가 아닌 경우 사용자 확인
    if [[ "$FORCE_MODE" != true ]]; then
        echo ""
        log_warning "다음 리소스가 삭제됩니다:"
        terraform show | head -20
        echo ""
        read -p "정말로 삭제하시겠습니까? (y/N): " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            log_info "Destroy가 취소되었습니다."
            cd "$ORIGINAL_DIR"
            exit 0
        fi
    fi
    
    # total.log에 실행 기록
    log_to_total "destroy" "$work_dir"
    
    # 로그 파일 헤더 작성
    create_log_header "$destroy_log_file" "Destroy" "$instance_name" "$work_dir"
    
    # 삭제 전 현재 상태 백업
    echo "Current Terraform State (before destroy):" >> "$destroy_log_file"
    terraform show >> "$destroy_log_file" 2>&1 || echo "Failed to get current state" >> "$destroy_log_file"
    echo "" >> "$destroy_log_file"
    
    # Terraform destroy 실행
    local terraform_cmd="terraform destroy -auto-approve"
    if [[ -n "$VAR_FILE" ]]; then
        terraform_cmd+=" -var-file=\"$VAR_FILE\""
    fi
    
    log_info "실행 명령어: $terraform_cmd"
    echo "Command: $terraform_cmd" >> "$destroy_log_file"
    echo "" >> "$destroy_log_file"
    
    if eval "$terraform_cmd" 2>&1 | tee -a "$destroy_log_file"; then
        log_success "Terraform Destroy 완료"
        
        echo ""
        log_info "=== Destroy 요약 정보 ==="
        log_info "작업 디렉토리: $work_dir"
        log_info "Destroy 로그 파일: $work_dir/$destroy_log_file"
        
        echo ""
        log_success "Destroy가 성공적으로 완료되었습니다."
        log_info "작업 디렉토리는 보존됩니다: $work_dir"
        
    else
        log_error "Terraform Destroy 실패"
        log_error "오류 로그 확인: $work_dir/$destroy_log_file"
        cd "$ORIGINAL_DIR"
        exit 1
    fi
    
    # 원래 디렉토리로 돌아가기
    cd "$ORIGINAL_DIR"
}

# 인스턴스 디렉토리 정리
clean_directories() {
    local found_dirs=()
    
    # 현재 디렉토리에서 인스턴스 디렉토리 찾기
    for dir in "$ORIGINAL_DIR"/*/; do
        if [[ -d "$dir" && "$(basename "$dir")" != "modules" ]]; then
        # 디렉토리 내에 terraform 파일이 있는지 확인
            if [[ -f "${dir}terraform.tfstate" ]] || [[ -f "${dir}logs/total.log" ]] || [[ -d "${dir}.terraform" ]]; then
                found_dirs+=("$(basename "$dir")")
            fi
        fi
    done
    
    if [[ ${#found_dirs[@]} -eq 0 ]]; then
        log_info "정리할 인스턴스 디렉토리가 없습니다."
        return
    fi
    
    log_warning "정리될 인스턴스 디렉토리 목록:"
    for dir in "${found_dirs[@]}"; do
        local dir_path="$ORIGINAL_DIR/$dir"
        local dir_size=$(du -sh "$dir_path" 2>/dev/null | cut -f1)
        local file_count=$(find "$dir_path" -type f | wc -l)
        log_info "- $dir (크기: $dir_size, 파일: $file_count개)"
    done
    
    echo ""
    read -p "계속 진행하시겠습니까? (y/N): " -n 1 -r
    echo ""
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        for dir in "${found_dirs[@]}"; do
            rm -rf "$ORIGINAL_DIR/$dir"
            log_success "디렉토리 삭제됨: $dir"
        done
        log_success "인스턴스 디렉토리들이 정리되었습니다."
    else
        log_info "정리가 취소되었습니다."
    fi
}

# 상태 및 디렉토리 정보 표시
show_status() {
    local instance_name
    instance_name=$(get_instance_name)
    
    echo ""
    log_info "=== 현재 상태 정보 ==="
    log_info "설정된 인스턴스 이름: $instance_name"
    log_info "변수 파일: $VAR_FILE"
    log_info "원본 디렉토리: $ORIGINAL_DIR"
    
    # 인스턴스 디렉토리 확인
    local work_dir="$ORIGINAL_DIR/$instance_name"
    if [[ -d "$work_dir" ]]; then
        log_info "작업 디렉토리: $work_dir (존재함)"
        
        # 디렉토리 내 파일 목록
        echo ""
        log_info "=== 작업 디렉토리 내용 ==="
        ls -la "$work_dir/"
        
        # total.log 내용 표시 (있는 경우)
        if [[ -f "$work_dir/logs/total.log" ]]; then
            echo ""
            log_info "=== 실행 히스토리 (total.log) ==="
            cat "$work_dir/logs/total.log"
        fi
        
        # Terraform 상태 확인
        if [[ -f "$work_dir/terraform.tfstate" ]]; then
            echo ""
            log_info "=== Terraform 상태 ==="
            cd "$work_dir"
            terraform state list 2>/dev/null || log_warning "상태 파일을 읽을 수 없습니다."
            cd "$ORIGINAL_DIR"
        fi
        
    else
        log_warning "작업 디렉토리: $work_dir (존재하지 않음)"
        log_info "먼저 'plan' 명령을 실행하여 디렉토리를 생성하세요."
    fi
}

# Terraform 상태 완전 초기화
reset_terraform_state() {
    local instance_name
    instance_name=$(get_instance_name)
    
    log_warning "Terraform 상태 완전 초기화 시작"
    log_info "대상 인스턴스: $instance_name"
    
    echo ""
    log_warning "다음 작업을 수행합니다:"
    echo "  1. OpenStack에서 관련 리소스 강제 삭제"
    echo "  2. 작업 디렉토리 완전 삭제"
    echo ""
    read -p "정말로 계속하시겠습니까? (y/N): " -n 1 -r
    echo ""
    
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        log_info "초기화가 취소되었습니다."
        return
    fi
    
    # 1. OpenStack 리소스 강제 정리
    if command -v openstack >/dev/null 2>&1; then
        log_info "OpenStack 리소스 정리 중..."
        
        # 인스턴스 삭제
        if openstack server show "$instance_name" >/dev/null 2>&1; then
            log_info "인스턴스 삭제: $instance_name"
            openstack server delete --force "$instance_name" 2>/dev/null || true
        fi
        
        # 관련 볼륨 정리
        local volumes=$(openstack volume list -f value -c ID -c Name 2>/dev/null | grep "$instance_name" | cut -d' ' -f1)
        for vol_id in $volumes; do
            log_info "볼륨 삭제: $vol_id"
            openstack volume delete "$vol_id" 2>/dev/null || true
        done
        
        # Floating IP 정리
        local floating_ips=$(openstack floating ip list -f value -c ID -c Description 2>/dev/null | grep "$instance_name" | cut -d' ' -f1)
        for fip_id in $floating_ips; do
            log_info "Floating IP 삭제: $fip_id"
            openstack floating ip delete "$fip_id" 2>/dev/null || true
        done
        
        log_success "OpenStack 리소스 정리 완료"
    else
        log_warning "OpenStack CLI를 사용할 수 없습니다."
    fi
    
    # 2. 작업 디렉토리 삭제
    local work_dir="$ORIGINAL_DIR/$instance_name"
    if [[ -d "$work_dir" ]]; then
        log_info "작업 디렉토리 삭제: $work_dir"
        rm -rf "$work_dir"
    fi
    
    # 3. 잠시 대기
    log_info "리소스 정리 완료 대기 중..."
    sleep 3
    
    # 4. 확인
    echo ""
    log_success "Terraform 상태 초기화 완료!"
    log_info "이제 새롭게 시작할 수 있습니다:"
    log_info "  ./run_terraform.sh plan"
    log_info "  ./run_terraform.sh apply"
    echo ""
}

# 메인 실행 로직
main() {
    log_info "Terraform 실행 스크립트 시작 (개선된 버전)"
    log_info "명령어: $COMMAND"
    log_info "원본 디렉토리: $ORIGINAL_DIR"
    
    case $COMMAND in
        help)
            show_help
            ;;
        status)
            show_status
            ;;
        clean)
            clean_directories
            ;;
        reset)
            reset_terraform_state
            ;;
        plan)
            validate_files
            terraform_plan
            ;;
        apply)
            validate_files
            terraform_apply
            ;;
        destroy)
            validate_files
            terraform_destroy
            ;;
        *)
            log_error "지원하지 않는 명령어: $COMMAND"
            show_help
            exit 1
            ;;
    esac
}

# 스크립트 실행
main "$@"
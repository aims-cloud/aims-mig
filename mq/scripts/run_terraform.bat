@echo off
REM Terraform 실행 스크립트 (Windows CMD 배치 파일 버전)
REM Usage: run_terraform.bat [plan|apply|destroy] [options]

setlocal enabledelayedexpansion

REM 기본 설정
set "COMMAND="
set "VAR_FILE=terraform.tfvars"
set "PLAN_OUTPUT="
set "FORCE_MODE=false"
set "ORIGINAL_DIR=%CD%"

REM 현재 날짜와 시간 생성
for /f "tokens=2 delims==" %%a in ('wmic OS Get localdatetime /value') do set "dt=%%a"
set "TIMESTAMP=%dt:~0,8%_%dt:~8,6%"

REM 색상 코드 정의 (Windows 10/11 ANSI 지원)
set "RED=[31m"
set "GREEN=[32m"
set "YELLOW=[33m"
set "BLUE=[34m"
set "NC=[0m"

REM 인수 파싱
:parse_args
if "%~1"=="" goto :check_command
if /i "%~1"=="plan" (
    set "COMMAND=plan"
    shift
    goto :parse_args
)
if /i "%~1"=="apply" (
    set "COMMAND=apply"
    shift
    goto :parse_args
)
if /i "%~1"=="destroy" (
    set "COMMAND=destroy"
    shift
    goto :parse_args
)
if /i "%~1"=="clean" (
    set "COMMAND=clean"
    shift
    goto :parse_args
)
if /i "%~1"=="reset" (
    set "COMMAND=reset"
    shift
    goto :parse_args
)
if /i "%~1"=="status" (
    set "COMMAND=status"
    shift
    goto :parse_args
)
if /i "%~1"=="help" (
    set "COMMAND=help"
    shift
    goto :parse_args
)
if /i "%~1"=="-v" (
    set "VAR_FILE=%~2"
    shift
    shift
    goto :parse_args
)
if /i "%~1"=="--var-file" (
    set "VAR_FILE=%~2"
    shift
    shift
    goto :parse_args
)
if /i "%~1"=="-o" (
    set "PLAN_OUTPUT=%~2"
    shift
    shift
    goto :parse_args
)
if /i "%~1"=="--output" (
    set "PLAN_OUTPUT=%~2"
    shift
    shift
    goto :parse_args
)
if /i "%~1"=="-f" (
    set "FORCE_MODE=true"
    shift
    goto :parse_args
)
if /i "%~1"=="--force" (
    set "FORCE_MODE=true"
    shift
    goto :parse_args
)
if /i "%~1"=="-h" (
    call :show_help
    exit /b 0
)
if /i "%~1"=="--help" (
    call :show_help
    exit /b 0
)
echo %RED%[ERROR]%NC% 알 수 없는 옵션: %~1
call :show_help
exit /b 1

:check_command
if "%COMMAND%"=="" (
    echo %RED%[ERROR]%NC% 명령어를 지정해주세요.
    call :show_help
    exit /b 1
)

REM 메인 실행 로직
echo %BLUE%[INFO]%NC% Terraform 실행 스크립트 시작 (Windows CMD 버전)
echo %BLUE%[INFO]%NC% 명령어: %COMMAND%
echo %BLUE%[INFO]%NC% 원본 디렉토리: %ORIGINAL_DIR%

if /i "%COMMAND%"=="help" (
    call :show_help
    goto :end
)
if /i "%COMMAND%"=="status" (
    call :show_status
    goto :end
)
if /i "%COMMAND%"=="clean" (
    call :clean_directories
    goto :end
)
if /i "%COMMAND%"=="reset" (
    call :reset_terraform_state
    goto :end
)
if /i "%COMMAND%"=="plan" (
    call :validate_files
    if errorlevel 1 exit /b 1
    call :terraform_plan
    goto :end
)
if /i "%COMMAND%"=="apply" (
    call :validate_files
    if errorlevel 1 exit /b 1
    call :terraform_apply
    goto :end
)
if /i "%COMMAND%"=="destroy" (
    call :validate_files
    if errorlevel 1 exit /b 1
    call :terraform_destroy
    goto :end
)

echo %RED%[ERROR]%NC% 지원하지 않는 명령어: %COMMAND%
call :show_help
exit /b 1

:end
cd /d "%ORIGINAL_DIR%"
exit /b 0

REM ==============================
REM 함수 정의 부분
REM ==============================

:show_help
echo.
echo Terraform 실행 스크립트 (Windows CMD 버전)
echo.
echo 사용법:
echo     run_terraform.bat ^<command^> [options]
echo.
echo Commands:
echo     plan      - 새 디렉토리 생성 후 plan 실행
echo     apply     - 기존 디렉토리에서 apply 실행
echo     destroy   - 기존 디렉토리에서 destroy 실행
echo     clean     - 생성된 인스턴스 디렉토리 정리
echo     reset     - Terraform 상태 완전 초기화
echo     status    - 현재 상태 및 디렉토리 정보 확인
echo     help      - 이 도움말 표시
echo.
echo 작업 흐름:
echo     1. plan    -^> 새 디렉토리 생성 및 plan 실행
echo     2. apply   -^> plan에서 생성된 디렉토리로 이동하여 apply 실행
echo     3. destroy -^> apply에서 사용된 디렉토리에서 destroy 실행
echo.
echo Options:
echo     -v, --var-file ^<file^>    - 변수 파일 지정 (기본값: terraform.tfvars)
echo     -o, --output ^<file^>      - Plan 출력 파일 지정 (plan 명령어에만 적용)
echo     -f, --force              - 확인 없이 강제 실행 (destroy에만 적용)
echo     -h, --help               - 도움말 표시
echo.
echo Examples:
echo     run_terraform.bat plan                    # 새 디렉토리에서 plan
echo     run_terraform.bat apply                   # 기존 디렉토리에서 apply
echo     run_terraform.bat destroy                 # 기존 디렉토리에서 destroy
echo     run_terraform.bat clean                   # 디렉토리 정리
echo.
goto :eof

:validate_files
echo %BLUE%[INFO]%NC% 필수 파일 검증 중...
if not exist "%ORIGINAL_DIR%\provider.tf" (
    echo %RED%[ERROR]%NC% 필수 파일이 누락되었습니다: provider.tf
    exit /b 1
)
if not exist "%ORIGINAL_DIR%\variables.tf" (
    echo %RED%[ERROR]%NC% 필수 파일이 누락되었습니다: variables.tf
    exit /b 1
)
if not exist "%ORIGINAL_DIR%\main.tf" (
    echo %RED%[ERROR]%NC% 필수 파일이 누락되었습니다: main.tf
    exit /b 1
)
if not exist "%ORIGINAL_DIR%\%VAR_FILE%" (
    echo %YELLOW%[WARNING]%NC% 변수 파일이 존재하지 않습니다: %VAR_FILE%
    echo %BLUE%[INFO]%NC% 기본 변수값으로 진행합니다.
    set "VAR_FILE="
)
goto :eof

:get_instance_name
set "INSTANCE_NAME="
if "%VAR_FILE%"=="" (
    set "INSTANCE_NAME=terraform-instance"
    goto :eof
)

REM tfvars 파일에서 instance_name 추출
if exist "%ORIGINAL_DIR%\%VAR_FILE%" (
    for /f "tokens=2 delims==" %%a in ('findstr /r "^[ ]*instance_name[ ]*=" "%ORIGINAL_DIR%\%VAR_FILE%"') do (
        set "temp_name=%%a"
        REM 따옴표와 공백 제거
        set "temp_name=!temp_name:"=!"
        set "temp_name=!temp_name: =!"
        set "INSTANCE_NAME=!temp_name!"
        goto :instance_name_found
    )
)

:instance_name_found
if "%INSTANCE_NAME%"=="" set "INSTANCE_NAME=terraform-instance"
goto :eof

:create_work_directory
call :get_instance_name
set "WORK_DIR=%ORIGINAL_DIR%\%INSTANCE_NAME%"

if exist "%WORK_DIR%" (
    echo %YELLOW%[WARNING]%NC% 기존 디렉토리가 존재합니다: %WORK_DIR%
    set /p "response=기존 디렉토리를 삭제하고 새로 생성하시겠습니까? (y/N): "
    if /i "!response!"=="y" (
        rmdir /s /q "%WORK_DIR%"
        echo %BLUE%[INFO]%NC% 기존 디렉토리 삭제됨
    ) else (
        echo %RED%[ERROR]%NC% 작업을 취소합니다.
        exit /b 1
    )
)

REM 새 디렉토리 생성
mkdir "%WORK_DIR%" 2>nul
echo %BLUE%[INFO]%NC% 작업 디렉토리 생성: %WORK_DIR%

REM 필요한 파일들 복사
call :copy_terraform_files "%WORK_DIR%"
goto :eof

:find_work_directory
call :get_instance_name
set "WORK_DIR=%ORIGINAL_DIR%\%INSTANCE_NAME%"

if not exist "%WORK_DIR%" (
    echo %RED%[ERROR]%NC% 작업 디렉토리가 존재하지 않습니다: %WORK_DIR%
    echo %RED%[ERROR]%NC% 먼저 'plan' 명령을 실행하여 디렉토리를 생성하세요.
    exit /b 1
)

if not exist "%WORK_DIR%\.terraform.lock.hcl" (
    echo %RED%[ERROR]%NC% Terraform이 초기화되지 않은 디렉토리입니다: %WORK_DIR%
    echo %RED%[ERROR]%NC% 먼저 'plan' 명령을 실행하세요.
    exit /b 1
)

echo %BLUE%[INFO]%NC% 기존 작업 디렉토리 사용: %WORK_DIR%
goto :eof

:copy_terraform_files
set "TARGET_DIR=%~1"

REM logs 디렉토리 생성
mkdir "%TARGET_DIR%\logs" 2>nul
echo %BLUE%[INFO]%NC% logs 디렉토리 생성됨

REM 메인 Terraform 파일들 복사
copy "%ORIGINAL_DIR%\*.tf" "%TARGET_DIR%\" >nul 2>&1

REM modules 디렉토리 복사
if exist "%ORIGINAL_DIR%\modules" (
    xcopy "%ORIGINAL_DIR%\modules" "%TARGET_DIR%\modules" /e /i /q >nul 2>&1
    echo %BLUE%[INFO]%NC% modules 디렉토리 복사됨
)

REM credentials.json 복사
if exist "%ORIGINAL_DIR%\credentials.json" (
    copy "%ORIGINAL_DIR%\credentials.json" "%TARGET_DIR%\" >nul 2>&1
    echo %BLUE%[INFO]%NC% credentials.json 복사됨
)

REM terraform.tfvars 복사
if not "%VAR_FILE%"=="" (
    if exist "%ORIGINAL_DIR%\%VAR_FILE%" (
        copy "%ORIGINAL_DIR%\%VAR_FILE%" "%TARGET_DIR%\" >nul 2>&1
        echo %BLUE%[INFO]%NC% 변수 파일 복사됨: %VAR_FILE%
    )
)

REM user_data 파일 복사
copy "%ORIGINAL_DIR%\*.ps1" "%TARGET_DIR%\" >nul 2>&1
copy "%ORIGINAL_DIR%\*.sh" "%TARGET_DIR%\" >nul 2>&1
copy "%ORIGINAL_DIR%\*.bat" "%TARGET_DIR%\" >nul 2>&1

goto :eof

:log_to_total
set "OPERATION=%~1"
set "LOG_WORK_DIR=%~2"
set "TOTAL_LOG=%LOG_WORK_DIR%\logs\total.log"

REM 현재 날짜와 시간
for /f "tokens=2 delims==" %%a in ('wmic OS Get localdatetime /value') do set "dt=%%a"
set "LOG_TIMESTAMP=%dt:~0,4%-%dt:~4,2%-%dt:~6,2% %dt:~8,2%:%dt:~10,2%:%dt:~12,2%"

echo [%LOG_TIMESTAMP%] %OPERATION% >> "%TOTAL_LOG%"
goto :eof

:create_log_header
set "LOG_FILE=%~1"
set "OPERATION=%~2"
set "LOG_INSTANCE_NAME=%~3"
set "LOG_WORK_DIR=%~4"

REM 현재 날짜와 시간
for /f "tokens=2 delims==" %%a in ('wmic OS Get localdatetime /value') do set "dt=%%a"
set "HEADER_TIMESTAMP=%dt:~0,4%-%dt:~4,2%-%dt:~6,2% %dt:~8,2%:%dt:~10,2%:%dt:~12,2%"

REM Terraform 버전 확인
terraform version >nul 2>&1
if errorlevel 1 (
    set "TF_VERSION=Not Found"
) else (
    for /f "tokens=2" %%v in ('terraform version 2^>nul ^| findstr "Terraform"') do set "TF_VERSION=%%v"
)

echo ================================================= > "%LOG_FILE%"
echo Terraform %OPERATION% Log >> "%LOG_FILE%"
echo ================================================= >> "%LOG_FILE%"
echo Instance Name: %LOG_INSTANCE_NAME% >> "%LOG_FILE%"
echo Work Directory: %LOG_WORK_DIR% >> "%LOG_FILE%"
echo Original Directory: %ORIGINAL_DIR% >> "%LOG_FILE%"
echo Timestamp: %HEADER_TIMESTAMP% >> "%LOG_FILE%"
echo User: %USERNAME% >> "%LOG_FILE%"
echo Host: %COMPUTERNAME% >> "%LOG_FILE%"
echo Terraform Version: %TF_VERSION% >> "%LOG_FILE%"
echo Var File: %VAR_FILE% >> "%LOG_FILE%"
echo ================================================= >> "%LOG_FILE%"
echo. >> "%LOG_FILE%"
echo Environment Information: >> "%LOG_FILE%"
echo - OS: %OS% >> "%LOG_FILE%"
echo - Architecture: %PROCESSOR_ARCHITECTURE% >> "%LOG_FILE%"
echo - Shell: CMD >> "%LOG_FILE%"
echo. >> "%LOG_FILE%"
goto :eof

:terraform_plan
call :create_work_directory
if errorlevel 1 exit /b 1

cd /d "%WORK_DIR%"

if "%PLAN_OUTPUT%"=="" set "PLAN_OUTPUT=plan.tfplan"
set "PLAN_LOG_FILE=logs\plan.log"

echo %BLUE%[INFO]%NC% Terraform Plan 실행 중...
echo %BLUE%[INFO]%NC% 인스턴스 이름: %INSTANCE_NAME%
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Plan 로그 파일: %WORK_DIR%\%PLAN_LOG_FILE%
echo %BLUE%[INFO]%NC% Plan 출력 파일: %WORK_DIR%\%PLAN_OUTPUT%

REM total.log에 실행 기록
call :log_to_total "plan" "%WORK_DIR%"

REM 로그 파일 헤더 작성
call :create_log_header "%PLAN_LOG_FILE%" "Plan" "%INSTANCE_NAME%" "%WORK_DIR%"
echo Plan Output: %PLAN_OUTPUT% >> "%PLAN_LOG_FILE%"
echo. >> "%PLAN_LOG_FILE%"

REM Terraform 초기화
echo %BLUE%[INFO]%NC% Terraform 초기화 중...
terraform init >> "%PLAN_LOG_FILE%" 2>&1
if errorlevel 1 (
    echo %RED%[ERROR]%NC% Terraform 초기화 실패
    cd /d "%ORIGINAL_DIR%"
    exit /b 1
)
echo %GREEN%[SUCCESS]%NC% Terraform 초기화 완료

REM Terraform plan 실행
set "TERRAFORM_CMD=terraform plan"
if not "%VAR_FILE%"=="" set "TERRAFORM_CMD=%TERRAFORM_CMD% -var-file="%VAR_FILE%""
set "TERRAFORM_CMD=%TERRAFORM_CMD% -out="%PLAN_OUTPUT%""

echo %BLUE%[INFO]%NC% 실행 명령어: %TERRAFORM_CMD%
echo Command: %TERRAFORM_CMD% >> "%PLAN_LOG_FILE%"
echo. >> "%PLAN_LOG_FILE%"

%TERRAFORM_CMD% >> "%PLAN_LOG_FILE%" 2>&1
if errorlevel 1 (
    echo %RED%[ERROR]%NC% Terraform Plan 실패
    echo %RED%[ERROR]%NC% 오류 로그 확인: %WORK_DIR%\%PLAN_LOG_FILE%
    cd /d "%ORIGINAL_DIR%"
    exit /b 1
)

echo %GREEN%[SUCCESS]%NC% Terraform Plan 완료
echo.
echo %BLUE%[INFO]%NC% === Plan 요약 정보 ===
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Plan 파일: %WORK_DIR%\%PLAN_OUTPUT%
echo %BLUE%[INFO]%NC% 로그 파일: %WORK_DIR%\%PLAN_LOG_FILE%
echo.
echo %GREEN%[SUCCESS]%NC% Plan이 성공적으로 완료되었습니다.
echo %BLUE%[INFO]%NC% Apply를 실행하려면: run_terraform.bat apply

cd /d "%ORIGINAL_DIR%"
goto :eof

:terraform_apply
call :find_work_directory
if errorlevel 1 exit /b 1

cd /d "%WORK_DIR%"

set "APPLY_LOG_FILE=logs\apply.log"

echo %BLUE%[INFO]%NC% Terraform Apply 실행 중...
echo %BLUE%[INFO]%NC% 인스턴스 이름: %INSTANCE_NAME%
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Apply 로그 파일: %WORK_DIR%\%APPLY_LOG_FILE%

REM total.log에 실행 기록
call :log_to_total "apply" "%WORK_DIR%"

REM 로그 파일 헤더 작성
call :create_log_header "%APPLY_LOG_FILE%" "Apply" "%INSTANCE_NAME%" "%WORK_DIR%"

REM Terraform apply 실행
set "TERRAFORM_CMD=terraform apply -auto-approve"
if not "%VAR_FILE%"=="" set "TERRAFORM_CMD=%TERRAFORM_CMD% -var-file="%VAR_FILE%""

echo %BLUE%[INFO]%NC% 실행 명령어: %TERRAFORM_CMD%
echo Command: %TERRAFORM_CMD% >> "%APPLY_LOG_FILE%"
echo. >> "%APPLY_LOG_FILE%"

%TERRAFORM_CMD% >> "%APPLY_LOG_FILE%" 2>&1
if errorlevel 1 (
    echo %RED%[ERROR]%NC% Terraform Apply 실패
    echo %RED%[ERROR]%NC% 오류 로그 확인: %WORK_DIR%\%APPLY_LOG_FILE%
    cd /d "%ORIGINAL_DIR%"
    exit /b 1
)

echo %GREEN%[SUCCESS]%NC% Terraform Apply 완료

REM Apply 후 출력 정보 표시
echo.
echo %BLUE%[INFO]%NC% === 생성된 리소스 정보 ===
terraform output

echo.
echo %BLUE%[INFO]%NC% === Apply 요약 정보 ===
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Apply 로그 파일: %WORK_DIR%\%APPLY_LOG_FILE%
echo %BLUE%[INFO]%NC% 상태 파일: %WORK_DIR%\terraform.tfstate

echo.
echo %GREEN%[SUCCESS]%NC% Apply가 성공적으로 완료되었습니다.
echo %BLUE%[INFO]%NC% Destroy를 실행하려면: run_terraform.bat destroy

cd /d "%ORIGINAL_DIR%"
goto :eof

:terraform_destroy
call :find_work_directory
if errorlevel 1 exit /b 1

cd /d "%WORK_DIR%"

set "DESTROY_LOG_FILE=logs\destroy.log"

echo %YELLOW%[WARNING]%NC% Terraform Destroy 실행 중...
echo %BLUE%[INFO]%NC% 인스턴스 이름: %INSTANCE_NAME%
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Destroy 로그 파일: %WORK_DIR%\%DESTROY_LOG_FILE%

REM 강제 모드가 아닌 경우 사용자 확인
if /i "%FORCE_MODE%"=="false" (
    echo.
    echo %YELLOW%[WARNING]%NC% 다음 리소스가 삭제됩니다:
    terraform show 2>nul | more /e +1
    echo.
    set /p "response=정말로 삭제하시겠습니까? (y/N): "
    if /i not "!response!"=="y" (
        echo %BLUE%[INFO]%NC% Destroy가 취소되었습니다.
        cd /d "%ORIGINAL_DIR%"
        exit /b 0
    )
)

REM total.log에 실행 기록
call :log_to_total "destroy" "%WORK_DIR%"

REM 로그 파일 헤더 작성
call :create_log_header "%DESTROY_LOG_FILE%" "Destroy" "%INSTANCE_NAME%" "%WORK_DIR%"

REM 삭제 전 현재 상태 백업
echo Current Terraform State (before destroy): >> "%DESTROY_LOG_FILE%"
terraform show >> "%DESTROY_LOG_FILE%" 2>&1
echo. >> "%DESTROY_LOG_FILE%"

REM Terraform destroy 실행
set "TERRAFORM_CMD=terraform destroy -auto-approve"
if not "%VAR_FILE%"=="" set "TERRAFORM_CMD=%TERRAFORM_CMD% -var-file="%VAR_FILE%""

echo %BLUE%[INFO]%NC% 실행 명령어: %TERRAFORM_CMD%
echo Command: %TERRAFORM_CMD% >> "%DESTROY_LOG_FILE%"
echo. >> "%DESTROY_LOG_FILE%"

%TERRAFORM_CMD% >> "%DESTROY_LOG_FILE%" 2>&1
if errorlevel 1 (
    echo %RED%[ERROR]%NC% Terraform Destroy 실패
    echo %RED%[ERROR]%NC% 오류 로그 확인: %WORK_DIR%\%DESTROY_LOG_FILE%
    cd /d "%ORIGINAL_DIR%"
    exit /b 1
)

echo %GREEN%[SUCCESS]%NC% Terraform Destroy 완료

echo.
echo %BLUE%[INFO]%NC% === Destroy 요약 정보 ===
echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR%
echo %BLUE%[INFO]%NC% Destroy 로그 파일: %WORK_DIR%\%DESTROY_LOG_FILE%

echo.
echo %GREEN%[SUCCESS]%NC% Destroy가 성공적으로 완료되었습니다.
echo %BLUE%[INFO]%NC% 작업 디렉토리는 보존됩니다: %WORK_DIR%

cd /d "%ORIGINAL_DIR%"
goto :eof

:clean_directories
echo %BLUE%[INFO]%NC% 인스턴스 디렉토리 정리 시작...

set "FOUND_DIRS="
set "DIR_COUNT=0"

REM 현재 디렉토리에서 인스턴스 디렉토리 찾기
for /d %%d in ("%ORIGINAL_DIR%\*") do (
    if /i not "%%~nd"=="modules" (
        if exist "%%d\terraform.tfstate" (
            set "FOUND_DIRS=!FOUND_DIRS! %%~nd"
            set /a DIR_COUNT+=1
        ) else if exist "%%d\logs\total.log" (
            set "FOUND_DIRS=!FOUND_DIRS! %%~nd"
            set /a DIR_COUNT+=1
        ) else if exist "%%d\.terraform" (
            set "FOUND_DIRS=!FOUND_DIRS! %%~nd"
            set /a DIR_COUNT+=1
        )
    )
)

if %DIR_COUNT%==0 (
    echo %BLUE%[INFO]%NC% 정리할 인스턴스 디렉토리가 없습니다.
    goto :eof
)

echo %YELLOW%[WARNING]%NC% 정리될 인스턴스 디렉토리 목록:
for %%d in (%FOUND_DIRS%) do (
    echo %BLUE%[INFO]%NC% - %%d
)

echo.
set /p "response=계속 진행하시겠습니까? (y/N): "
if /i "!response!"=="y" (
    for %%d in (%FOUND_DIRS%) do (
        rmdir /s /q "%ORIGINAL_DIR%\%%d"
        echo %GREEN%[SUCCESS]%NC% 디렉토리 삭제됨: %%d
    )
    echo %GREEN%[SUCCESS]%NC% 인스턴스 디렉토리들이 정리되었습니다.
) else (
    echo %BLUE%[INFO]%NC% 정리가 취소되었습니다.
)
goto :eof

:show_status
call :get_instance_name

echo.
echo %BLUE%[INFO]%NC% === 현재 상태 정보 ===
echo %BLUE%[INFO]%NC% 설정된 인스턴스 이름: %INSTANCE_NAME%
echo %BLUE%[INFO]%NC% 변수 파일: %VAR_FILE%
echo %BLUE%[INFO]%NC% 원본 디렉토리: %ORIGINAL_DIR%

REM 인스턴스 디렉토리 확인
set "WORK_DIR=%ORIGINAL_DIR%\%INSTANCE_NAME%"
if exist "%WORK_DIR%" (
    echo %BLUE%[INFO]%NC% 작업 디렉토리: %WORK_DIR% (존재함)
    
    REM 디렉토리 내 파일 목록
    echo.
    echo %BLUE%[INFO]%NC% === 작업 디렉토리 내용 ===
    dir "%WORK_DIR%" /b
    
    REM total.log 내용 표시
    if exist "%WORK_DIR%\logs\total.log" (
        echo.
        echo %BLUE%[INFO]%NC% === 실행 히스토리 (total.log) ===
        type "%WORK_DIR%\logs\total.log"
    )
    
    REM Terraform 상태 확인
    if exist "%WORK_DIR%\terraform.tfstate" (
        echo.
        echo %BLUE%[INFO]%NC% === Terraform 상태 ===
        cd /d "%WORK_DIR%"
        terraform state list 2>nul
        cd /d "%ORIGINAL_DIR%"
    )
) else (
    echo %YELLOW%[WARNING]%NC% 작업 디렉토리: %WORK_DIR% (존재하지 않음)
    echo %BLUE%[INFO]%NC% 먼저 'plan' 명령을 실행하여 디렉토리를 생성하세요.
)
goto :eof

:reset_terraform_state
call :get_instance_name

echo %YELLOW%[WARNING]%NC% Terraform 상태 완전 초기화 시작
echo %BLUE%[INFO]%NC% 대상 인스턴스: %INSTANCE_NAME%

echo.
echo %YELLOW%[WARNING]%NC% 다음 작업을 수행합니다:
echo   1. OpenStack에서 관련 리소스 강제 삭제
echo   2. 작업 디렉토리 완전 삭제
echo.
set /p "response=정말로 계속하시겠습니까? (y/N): "

if /i not "!response!"=="y" (
    echo %BLUE%[INFO]%NC% 초기화가 취소되었습니다.
    goto :eof
)

REM 1. OpenStack 리소스 강제 정리
openstack --version >nul 2>&1
if not errorlevel 1 (
    echo %BLUE%[INFO]%NC% OpenStack 리소스 정리 중...
    
    REM 인스턴스 삭제
    openstack server show "%INSTANCE_NAME%" >nul 2>&1
    if not errorlevel 1 (
        echo %BLUE%[INFO]%NC% 인스턴스 삭제: %INSTANCE_NAME%
        openstack server delete --force "%INSTANCE_NAME%" >nul 2>&1
    )
    
    REM 관련 볼륨 정리
    for /f "tokens=1" %%v in ('openstack volume list -f value -c ID -c Name 2^>nul ^| findstr "%INSTANCE_NAME%"') do (
        echo %BLUE%[INFO]%NC% 볼륨 삭제: %%v
        openstack volume delete "%%v" >nul 2>&1
    )
    
    REM Floating IP 정리
    for /f "tokens=1" %%f in ('openstack floating ip list -f value -c ID -c Description 2^>nul ^| findstr "%INSTANCE_NAME%"') do (
        echo %BLUE%[INFO]%NC% Floating IP 삭제: %%f
        openstack floating ip delete "%%f" >nul 2>&1
    )
    
    echo %GREEN%[SUCCESS]%NC% OpenStack 리소스 정리 완료
) else (
    echo %YELLOW%[WARNING]%NC% OpenStack CLI를 사용할 수 없습니다.
)

REM 2. 작업 디렉토리 삭제
set "WORK_DIR=%ORIGINAL_DIR%\%INSTANCE_NAME%"
if exist "%WORK_DIR%" (
    echo %BLUE%[INFO]%NC% 작업 디렉토리 삭제: %WORK_DIR%
    rmdir /s /q "%WORK_DIR%"
)

REM 3. 잠시 대기
echo %BLUE%[INFO]%NC% 리소스 정리 완료 대기 중...
timeout /t 3 /nobreak >nul

REM 4. 확인
echo.
echo %GREEN%[SUCCESS]%NC% Terraform 상태 초기화 완료!
echo %BLUE%[INFO]%NC% 이제 새롭게 시작할 수 있습니다:
echo %BLUE%[INFO]%NC%   run_terraform.bat plan
echo %BLUE%[INFO]%NC%   run_terraform.bat apply
echo.
goto :eof
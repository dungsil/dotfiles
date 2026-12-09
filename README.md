# dotfiles

개인 개발 환경 구성을 선언적으로 관리하기 위한 dotfiles 저장소입니다.

## 구조

```text
dotfiles/
├── .gitconfig                     # Git 전역 설정
├── windows.ps1                    # Windows 진입점 (환경 자동 감지 + WinGet 구성 적용/검증)
├── bootstrap/
│   └── windows/
│       ├── terminal/
│       │   └── apply-settings.ps1  # Windows Terminal settings.json 병합
│       └── winget/
│           ├── system.dsc.yaml    # Windows 시스템/개발자 설정
│           └── packages.dsc.yaml  # 필수 패키지 목록
├── .gitattributes
├── .gitignore
└── README.md
```

